import Foundation

/// The language a voice is chosen for comes first: the user's own languages (the system's and those of the books
/// read) before the rest, and then only what speaks the chosen one.
public enum VoiceLanguages {
    /// The user's languages, as base tags: the system's preferred ones first, then the books', each once.
    public static func mine(system: [String], books: [String]) -> [String] {
        var seen = Set<String>()
        return (system + books).map(LanguageTag.base).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// A list of the books' languages with this one put first, kept short.
    public static func remembering(_ language: String, in list: [String], limit: Int = 6) -> [String] {
        let base = LanguageTag.base(language)
        guard !base.isEmpty else { return list }
        return Array(([base] + list.map(LanguageTag.base).filter { $0 != base }).prefix(max(1, limit)))
    }

    /// The languages of `available` not among `mine`, as base tags, each once, in the order `name` sorts them.
    public static func others(_ available: [String], mine: [String], name: (String) -> String) -> [String] {
        let own = Set(mine.map(LanguageTag.base))
        let rest = Set(available.map(LanguageTag.base)).subtracting(own).filter { !$0.isEmpty }
        return rest.sorted { name($0).localizedCompare(name($1)) == .orderedAscending }
    }
}

extension VoiceInfo {
    /// The voices that speak a language, all of them when none is chosen.
    public static func speaking(_ language: String?, among voices: [VoiceInfo]) -> [VoiceInfo] {
        guard let language, !language.isEmpty else { return voices }
        return voices.filter { $0.speaks(language) }
    }
}
