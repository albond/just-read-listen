import Foundation

/// What the book rules need to know about a language. Our own layer on top of the ported tokenizers.
public enum BookLanguages {
    /// Languages written without spaces between words, where each character is a word for word streams.
    public static let characterBased: Set<String> = ["zh", "ja", "th", "lo", "km", "my"]

    public static func isCharacterBased(_ language: String) -> Bool {
        characterBased.contains(LanguageTag.base(language))
    }

    /// Abbreviations that come before a name, a number or more of the sentence and so never end one, written in
    /// lower case without their last dot. A piece that ends with one goes on into the next. Units and words that
    /// often end a sentence ("грн.", "etc.") are left out on purpose.
    public static let abbreviations: [String: Set<String>] = [
        "en": ["mr", "mrs", "ms", "dr", "prof", "st", "jr", "sr", "vs", "e.g", "i.e", "cf", "fig", "vol", "ch", "capt",
               "col", "gen", "lt", "sgt", "rev", "hon", "mt", "ft", "approx", "dept"],
        "ru": ["т.е", "т.к", "т.н", "т.ч", "им", "св", "проф", "акад", "ул", "пр", "просп", "пер", "кв", "стр", "рис",
               "табл", "см", "ср", "напр", "гр", "тов", "г-н", "г-жа", "ген", "полк", "кап", "доц", "канд", "д-р",
               "р-н", "обл", "англ", "франц", "нем", "лат",
               "греч", "др.-греч", "ст", "гл", "пп"],
        "uk": ["т.б", "т.зв", "ім", "св", "проф", "акад", "вул", "просп", "пров", "кв", "стор", "рис", "табл", "див",
               "напр", "гр", "ген", "полк", "доц", "канд", "д-р", "пан", "пані",
               "обл", "р-н", "англ", "нім", "франц", "лат", "ст", "гл"],
        "be": ["вул", "праф", "акад", "св", "стар", "мал", "табл", "гл", "напр", "ст"],
        "de": ["z.b", "bzw", "dr", "prof", "nr", "str", "ca", "vgl", "ggf", "evtl", "hr", "fr", "bd", "d.h"],
        "fr": ["m", "mme", "mlle", "dr", "p.ex", "cf", "av", "bd", "st", "ste", "vol", "chap"],
        "es": ["sr", "sra", "srta", "dr", "dra", "ud", "uds", "pág", "p.ej", "av", "vol", "cap"],
        "it": ["sig", "sig.ra", "dott", "prof", "ing", "avv", "pag", "vol", "cap"],
        "pl": ["np", "tzn", "tj", "prof", "dr", "inż", "ul", "al", "pl", "str", "rys", "tab", "wg"],
    ]

    /// The abbreviations for a language, with the English ones too, since books quote English names.
    public static func abbreviations(for language: String) -> Set<String> {
        let base = LanguageTag.base(language)
        return (abbreviations[base] ?? []).union(abbreviations["en"] ?? [])
    }

    /// The word tokenizer for a language's book text: one character per word where words have no spaces.
    public static func wordTokenizer(for language: String, ignorePunctuation: Bool = true) -> BasicWordTokenizer {
        BasicWordTokenizer(ignorePunctuation: ignorePunctuation, splitCharacter: isCharacterBased(language))
    }
}
