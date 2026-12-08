import Foundation

/// A translation of the app's interface that anyone can make: a JSON file with the app's strings (its English
/// text is the key) and their translations. A pack may bring a language the app doesn't ship, or correct one it
/// does; strings the pack leaves out stay in the app's own language.
public struct LanguagePack: Codable, Hashable, Sendable {
    /// The file format; packs of a newer format are refused.
    public var format: Int
    /// The language's code (BCP 47), such as "eo" or "uk".
    public var language: String
    /// The language's name in that language, as the list of packs shows it.
    public var name: String
    /// Who made it, if they want to say.
    public var author: String?
    /// English text → translation. An empty translation counts as not translated.
    public var strings: [String: String]

    public static let currentFormat = 1

    public init(language: String, name: String, author: String? = nil, strings: [String: String] = [:]) {
        format = Self.currentFormat
        self.language = language
        self.name = name
        self.author = author
        self.strings = strings
    }

    /// A pack to translate: every string of the app, each with its English text, so a translator replaces them.
    public static func template(language: String, name: String, keys: some Sequence<String>) -> LanguagePack {
        LanguagePack(language: language, name: name, strings: Dictionary(keys.map { ($0, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws(PackError) -> LanguagePack {
        let pack: LanguagePack
        do { pack = try JSONDecoder().decode(LanguagePack.self, from: data) } catch { throw .unreadable }
        guard pack.format <= currentFormat else { throw .newerFormat(pack.format) }
        guard !pack.language.trimmingCharacters(in: .whitespaces).isEmpty else { throw .noLanguage }
        return pack
    }

    /// What the pack covers of `keys`, the app's strings: the strings it translates, those it leaves out, and
    /// those whose placeholders don't match the English text (they are not used).
    public func review(against keys: Set<String>) -> PackReview {
        var translated = 0
        var mismatched: [String] = []
        for key in keys {
            guard let value = strings[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if Placeholders.match(key, value) { translated += 1 } else { mismatched.append(key) }
        }
        let unknown = strings.keys.filter { !keys.contains($0) }.count
        return PackReview(total: keys.count, translated: translated, mismatched: mismatched.sorted(), unknown: unknown)
    }

    /// The translations to use: only the strings with a translation whose placeholders match.
    public func usable() -> [String: String] {
        strings.filter { key, value in
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && Placeholders.match(key, value)
        }
    }
}

public enum PackError: Error, Equatable, Sendable {
    case unreadable
    case newerFormat(Int)
    case noLanguage
}

/// How much of the app a pack translates.
public struct PackReview: Equatable, Sendable {
    public var total: Int
    public var translated: Int
    /// Strings whose translation has other placeholders than the English text; they stay in English.
    public var mismatched: [String]
    /// Strings in the pack the app no longer has.
    public var unknown: Int

    public var fraction: Double { total == 0 ? 1 : Double(translated) / Double(total) }
}
