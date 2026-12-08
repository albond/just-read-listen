import Foundation

/// Mends the cuts a sentence tokenizer makes after a full stop that does not end a sentence: after an abbreviation
/// ("Mrs.", "Dr.", "див."), after an initial ("J. R. R. Tolkien", "Т. Г. Шевченко") and before a word in lower case.
public enum SentenceJoins {
    /// The pieces with every wrong cut joined back: a piece is joined to the next when its last word is an
    /// abbreviation of the language, or a capital initial, or when the next piece starts in lower case. A word
    /// right after a number ("1799 р.", "5 Uhr.") may be a unit that ends the sentence, so it is no reason to join.
    static func mend(_ spans: [NSRange], in units: NSString, language: String?) -> [NSRange] {
        guard spans.count > 1 else { return spans }
        let known = abbreviations(for: language)
        let code = language.map { Locale.Language(identifier: $0).languageCode?.identifier ?? $0 }
        var result: [NSRange] = [spans[0]]
        for next in spans.dropFirst() {
            let last = result[result.count - 1]
            if joins(last, to: next, in: units, known: known, language: code) {
                result[result.count - 1] = NSRange(location: last.location, length: NSMaxRange(next) - last.location)
            } else {
                result.append(next)
            }
        }
        return result
    }

    private static func joins(_ piece: NSRange, to next: NSRange, in units: NSString, known: Set<String>, language: String?) -> Bool {
        let text = units.substring(with: piece)
        let following = units.substring(with: next)
        guard let start = following.first(where: { $0.isLetter || $0.isNumber }) else { return false }
        // A sentence does not start in lower case.
        if start.isLowercase { return true }
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return false }
        let words = text.dropLast().split(whereSeparator: { $0.isWhitespace })
        guard let lastWord = words.last else { return false }
        // The word itself, without the brackets and quotes before it.
        let word = String(lastWord.drop(while: { !$0.isLetter }))
        guard !word.isEmpty else { return false }
        if words.count > 1, let before = words.dropLast().last, before.contains(where: \.isNumber) { return false }
        // A capital initial before a name. A letter that is also a word ("I", "Я") ends its sentence unless
        // another initial follows it ("I. M. Pei", "Т. Г. Шевченко").
        if word.count == 1, let letter = word.first, letter.isUppercase, start.isUppercase {
            guard pronouns(for: language).contains(word) else { return true }
            return following.trimmingCharacters(in: .whitespaces).wholeMatch(of: /\p{Lu}\..*/.dotMatchesNewlines()) != nil
        }
        return known.contains(word.lowercased())
    }

    /// One-letter words in capitals that end a sentence as often as they stand for a name: "I", "Я".
    static func pronouns(for language: String?) -> Set<String> {
        switch language {
        case nil: ["I", "Я"]
        case "en": ["I"]
        case "ru", "uk", "be": ["Я"]
        default: []
        }
    }

    /// The abbreviations of a language that do not end a sentence, in lower case and without the last full stop;
    /// with no language, those of every language.
    static func abbreviations(for language: String?) -> Set<String> {
        guard let language else { return Set(table.values.flatMap { $0 }) }
        let code = Locale.Language(identifier: language).languageCode?.identifier ?? language
        return table[code] ?? []
    }

    /// Titles and words that stand before a name or a number, per language.
    static let table: [String: Set<String>] = [
        "en": ["mr", "mrs", "ms", "messrs", "dr", "prof", "st", "mt", "rev", "fr", "gen", "col", "capt", "lt", "sgt",
               "gov", "sen", "rep", "hon", "e.g", "i.e", "cf", "vs", "fig", "ch", "vol", "pp"],
        "ru": ["г", "гг", "гр", "ул", "просп", "пл", "пер", "кв", "стр", "см", "напр", "проф", "акад", "доц",
               "им", "тов", "св", "ст", "рис", "табл", "гл", "ср", "т"],
        "uk": ["м", "вул", "просп", "пл", "пров", "буд", "кв", "стор", "див", "напр", "проф", "акад", "доц", "ім",
               "св", "ст", "рис", "табл", "розд", "гр", "т"],
        "be": ["г", "вул", "пл", "д", "кв", "стар", "гл", "напр", "праф", "акад", "ім", "св", "ст", "рыс", "табл"],
        "de": ["dr", "prof", "hr", "hrn", "fr", "str", "nr", "vgl", "bzw", "ca", "st", "bd", "kap", "abb", "tab"],
        "fr": ["m", "mm", "mme", "mmes", "mlle", "dr", "pr", "me", "mgr", "st", "ste", "cf", "p", "vol", "chap", "fig"],
        "es": ["sr", "sra", "srta", "sres", "dr", "dra", "d", "dña", "ud", "uds", "prof", "lic", "ing", "av", "pág",
               "p", "vol", "cap", "fig", "sto", "sta"],
        "it": ["sig", "sig.ra", "sig.na", "sigg", "dott", "dott.ssa", "prof", "avv", "ing", "geom", "pag", "p", "vol",
               "cap", "fig", "s"],
        "pt": ["sr", "sra", "srta", "dr", "dra", "prof", "profa", "eng", "av", "pág", "p", "vol", "cap", "fig", "sto", "sta"],
        "pl": ["dr", "prof", "mgr", "inż", "ks", "św", "ul", "al", "pl", "zob", "np", "str", "tzw", "im", "nr", "por",
               "płk", "gen", "ppłk", "kpt", "ryc", "tab", "rozdz"],
        "nl": ["dhr", "mevr", "mr", "dr", "prof", "ir", "drs", "ing", "st", "blz", "bijv", "vgl", "nr", "fig", "hfst"],
        "cs": ["p", "pí", "sl", "dr", "prof", "ing", "mgr", "ul", "nám", "č", "str", "obr", "tab", "kap", "tzv", "např", "srov", "sv"],
    ]
}

/// How a sentence goes on over the break between two pages of a book of pages, for the voice and the
/// search, in Original (one paragraph a page) and in Adapted (a flowing block, `BlockStyle.flowsOn`) alike. Decided
/// from the text itself: the page does not end a sentence, and its last mark or the next page's first letter shows
/// that the sentence goes on; a hyphen at the end of the page joins the word when the next page goes on in lower case.
public enum PageBreakJoin {
    /// How the end of one page meets the start of the next.
    public enum Join: Hashable, Sendable {
        /// A space between them.
        case space
        /// Nothing between them: a script written without spaces, or a hyphen or a dash kept.
        case close
        /// The word is joined, and the hyphen at the end of the page is left out ("beau-" + "tiful").
        case word
    }

    /// Full stops, question and exclamation marks and ellipses of the scripts the reader knows.
    static let terminators: Set<Character> = [".", "!", "?", "…", "。", "！", "？", "‼", "⁇", "⁈", "⁉", "؟", "۔", "।", "॥"]
    /// Closing quotes and brackets that may follow the end of a sentence.
    static let closers: Set<Character> = ["\"", "'", "”", "’", "»", "›", ")", "]", "}", "」", "』", "）", "】", "〉", "》", "“", "‘", "«"]
    /// Marks after which a sentence clearly goes on.
    static let goesOn: Set<Character> = [",", ";", "-", "\u{2010}", "\u{00AD}", "\u{2013}", "\u{2014}", "、", "，", "；"]

    /// How the text `end` (the end of a page) meets `start` (the start of the next page), or nil when the sentence ends
    /// there. `flowsOn` is the adapter's own word for the block (`BlockStyle.flowsOn`): it counts as "goes on".
    public static func join(_ end: some StringProtocol, _ start: some StringProtocol, flowsOn: Bool = false) -> Join? {
        let tail = Array(end.reversed().drop(while: \.isWhitespace))
        guard let last = tail.first, let first = start.first(where: { !$0.isWhitespace }) else { return nil }
        // The end of a sentence, before any closing quotes and brackets.
        if let mark = tail.first(where: { !closers.contains($0) }), terminators.contains(mark) { return nil }
        // A split word and a close join: the rules of the text Adapted shows (`LineEndJoin`), so the voice and the
        // search join exactly where the reader sees a joined word.
        if LineEndJoin.dropsHyphen(end, before: start) { return .word }
        func unspaced(_ character: Character) -> Bool { character.unicodeScalars.first.map { Script.isUnspaced($0.value) } ?? false }
        let noSpaces = unspaced(last) || unspaced(first)
        let lower = first.isLetter && first.isLowercase
        guard flowsOn || lower || noSpaces || goesOn.contains(last) || last.isLowercase else { return nil }
        return LineEndJoin.joinsClose(last, first, previous: tail.count > 1 ? tail[1] : nil) ? .close : .space
    }
}

/// The hyphens and dashes of a word or a phrase cut at the end of a line or a page: one rule for the text the adapted
/// view of a book of pages shows (`PageReflowJoin` in Formats) and for what the voice reads and the search finds over
/// a page break (`PageBreakJoin`).
public enum LineEndJoin {
    /// A hyphen that may split a word at a line end.
    public static func isHyphen(_ character: Character) -> Bool {
        character == "-" || character == "\u{2010}" || character == "\u{00AD}"
    }

    /// A dash that is set close to the words around it when the letter before it touches it.
    public static func isDash(_ character: Character) -> Bool {
        character == "\u{2013}" || character == "\u{2014}"
    }

    /// The line ends with a hyphen that splits a word: a letter, then a hyphen (or a soft hyphen after anything).
    public static func endsWithWordHyphen(_ line: some StringProtocol) -> Bool {
        let trimmed = line.reversed().drop(while: \.isWhitespace)
        guard let last = trimmed.first else { return false }
        if last == "\u{00AD}" { return true }
        guard isHyphen(last), let before = trimmed.dropFirst().first else { return false }
        return before.isLetter
    }

    /// The word split by a line-end hyphen goes on after it: the next line starts with a letter in lower case (or a
    /// letter of a script without case: Hebrew, Arabic). A capital after the hyphen ("Anglo-" + "Saxon") keeps the hyphen.
    public static func continuesWord(_ next: some StringProtocol) -> Bool {
        guard let first = next.first(where: { !$0.isWhitespace }) else { return false }
        return first.isLetter && !first.isUppercase
    }

    /// The hyphen at the end of `line` is dropped when joined to `next`: the word goes on.
    public static func dropsHyphen(_ line: some StringProtocol, before next: some StringProtocol) -> Bool {
        guard endsWithWordHyphen(line) else { return false }
        if line.reversed().drop(while: \.isWhitespace).first == "\u{00AD}" { return true }
        return continuesWord(next)
    }

    /// Joining after `before` (with `previous` before it) and ahead of `after` needs no space: a hyphen kept, a dash set
    /// close to the letter before it, or a script written without spaces on either side.
    public static func joinsClose(_ before: Character?, _ after: Character?, previous: Character?) -> Bool {
        if let before, isHyphen(before) { return true }
        if let before, isDash(before), previous?.isLetter == true { return true }
        if let before, before.unicodeScalars.first.map({ Script.isUnspaced($0.value) }) == true { return true }
        if let after, after.unicodeScalars.first.map({ Script.isUnspaced($0.value) }) == true { return true }
        return false
    }
}
