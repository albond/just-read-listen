import Foundation

/// Finds the language of a text by the letters of every language's alphabet (`LanguageAlphabets`), rarest letters
/// first. The letter index is built on first use, so the first call is best made off the main actor.
public nonisolated enum LetterLanguage {
    public struct Detection: Sendable, Equatable {
        /// A code from `LanguageAlphabets`: a BCP 47 language, with a script when it is not the default one
        /// (`sr` is Cyrillic, `sr-Latn` Latin; `zh` Simplified, `zh-Hant` Traditional; `yue` Cantonese in
        /// Traditional characters, `yue-Hans` in Simplified). It is a language tag, not a voice or hyphenation
        /// locale: callers map it where the OS names the language differently (Cantonese voices are `zh-HK`,
        /// Traditional Chinese ones `zh-TW`), and may fall back through `tied`.
        public var language: String
        /// The letters that narrowed the candidates, rarest first. When the rarest letter the candidates have
        /// narrows nothing (every candidate has it), it still leads the list.
        public var decidingLetters: [String]
        /// The languages that fit before the conflict was settled, in table order. One language when there was no
        /// conflict.
        public var tied: [String]
    }

    /// The knobs of the detection. The defaults suit a chapter; every one can be changed by the caller.
    public struct Options: Sendable, Equatable {
        /// How many letters are sampled from the start of the text.
        public var sampleLimit: Int
        /// The smallest share of the sampled letters that lets a letter take part.
        public var minShare: Double
        /// From this sample size on, a letter must be seen at least `minCount` times to take part.
        public var pairSample: Int
        public var minCount: Int
        /// A language is plausible when its alphabet covers at most this share of the taking-part letters less than
        /// the best alphabet does.
        public var plausibleSlack: Double
        /// The share of the taking-part letters by which a language must fit worse to be dropped, both when a rare
        /// letter narrows the candidates and when the best fit is chosen. At least one letter.
        public var margin: Double
        /// From this sample size on, the alphabet with the fewest unused letters wins a conflict (see step 6); below
        /// it the first in `preferredOrder` does.
        public var tightMinSample: Int

        public init(
            sampleLimit: Int = 3000,
            minShare: Double = 0.002,
            pairSample: Int = 100,
            minCount: Int = 2,
            plausibleSlack: Double = 0.1,
            margin: Double = 0.005,
            tightMinSample: Int = 200
        ) {
            self.sampleLimit = sampleLimit
            self.minShare = minShare
            self.pairSample = pairSample
            self.minCount = minCount
            self.plausibleSlack = plausibleSlack
            self.margin = margin
            self.tightMinSample = tightMinSample
        }
    }

    /// The languages most books are written in. In a conflict the metadata language still wins; otherwise these
    /// go first, so a plain a–z text is English rather than one of the many smaller languages whose alphabet also
    /// covers it. Among them the order settles what the fit does not (en before id, ru before bg on a short text).
    public static let preferredOrder = [
        "en", "zh", "zh-Hant", "es", "ar", "hi", "pt", "fr", "ru", "uk", "de", "ja", "ko", "it", "pl", "tr",
        "nl", "id", "vi", "fa", "th", "el", "he", "cs", "sv", "hu", "ro", "nb", "da", "fi", "hr", "sr", "bg",
        "sk", "sl", "lt", "lv", "et", "be", "kk", "mk", "ca", "sq", "fil", "bn", "ta", "ur", "mr",
    ]

    /// A variant and its usual twin. Their alphabets are joined in the index (a character the Cantonese set happens
    /// to list does not make a Traditional Chinese text Cantonese), and in a conflict the variant gives way unless
    /// the metadata names it.
    public static let yieldsTo = [
        "yue-Hans": "zh", "yue": "zh-Hant", "no": "nb", "nn": "nb", "ms": "id", "bs": "hr", "sr-Latn": "hr",
    ]

    public static func detect(
        _ text: some StringProtocol, metadata: String? = nil, options: Options = Options()
    ) -> Detection? {
        let index = LetterIndex.shared
        let sample = index.sample(text, limit: options.sampleLimit)
        guard sample.total > 0 else { return nil }

        var threshold = max(1, Int((Double(sample.total) * options.minShare).rounded(.up)))
        if sample.total >= options.pairSample { threshold = max(threshold, options.minCount) }
        var deciding = sample.counts.filter { $0.value >= threshold }
        if deciding.isEmpty { deciding = sample.counts }

        let ordered = deciding.map { (letter: $0.key, count: $0.value, set: index.set(of: $0.key)!) }
            .sorted {
                let left = index.rarity($0.set), right = index.rarity($1.set)
                if left != right { return left < right }
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.letter < $1.letter
            }

        let decidingTotal = ordered.reduce(0) { $0 + $1.count }
        var uncovered = [Int](repeating: decidingTotal, count: index.languages.count)
        for item in ordered {
            for language in index.sets[item.set].members { uncovered[language] -= item.count }
        }
        let margin = max(1, Int((Double(decidingTotal) * options.margin).rounded(.up)))

        // Plausible languages: the alphabets that leave little of the sample uncovered. A letter only an implausible
        // alphabet has (a kanji missing from the Chinese set, a foreign quote) does not start the narrowing.
        let ceiling = uncovered.min()! + Int(Double(decidingTotal) * options.plausibleSlack)
        var candidates = LanguageSet()
        for (language, count) in uncovered.enumerated() where count <= ceiling { candidates.insert(language) }

        var decidingLetters: [String] = []
        for item in ordered {
            if candidates.count == 1 && !decidingLetters.isEmpty { break }
            let narrowed = candidates.intersection(index.sets[item.set])
            if narrowed.isEmpty { continue }
            if narrowed == candidates {
                if decidingLetters.isEmpty { decidingLetters.append(item.letter) }
                continue
            }
            let kept = narrowed.members.map { uncovered[$0] }.min()!
            let dropped = candidates.subtracting(narrowed).members.map { uncovered[$0] }.min()!
            guard dropped - kept >= margin else { continue }
            candidates = narrowed
            decidingLetters.append(item.letter)
        }

        let members = candidates.members
        let best = members.map { uncovered[$0] }.min()!
        let tied = members.filter { uncovered[$0] - best < margin }

        let winner = tied.count == 1
            ? tied[0]
            : settle(tied, metadata: metadata, sample: sample, options: options, index: index)
        return Detection(
            language: index.languages[winner],
            decidingLetters: decidingLetters,
            tied: tied.map { index.languages[$0] }
        )
    }

    /// Picks one of several languages that fit the sample.
    private static func settle(
        _ tied: [Int], metadata: String?, sample: LetterIndex.Sample, options: Options, index: LetterIndex
    ) -> Int {
        if let metadata, let match = metadataMatch(metadata, among: tied, index: index) { return match }
        let tiedCodes = Set(tied.map { index.languages[$0] })
        var tied = tied.filter { language in
            guard let twin = yieldsTo[index.languages[language]] else { return true }
            return !tiedCodes.contains(twin)
        }
        let preferred = tied.filter { preferredRank[index.languages[$0]] != nil }
        if !preferred.isEmpty { tied = preferred }
        // The place in `preferredOrder`, then in the table.
        let rank = { (language: Int) in preferredRank[index.languages[language]] ?? preferredOrder.count + language }
        tied.sort { rank($0) < rank($1) }
        guard tied.count > 1, sample.total >= options.tightMinSample else { return tied[0] }
        // Unused: the letters of the alphabet the sample never has. A letter seen even once is not absent, so it
        // counts as used though it may be under the threshold.
        var seen = [Int](repeating: 0, count: index.languages.count)
        for letter in sample.counts.keys {
            for language in index.languages(of: letter)!.members { seen[language] += 1 }
        }
        return tied.min { (index.sizes[$0] - seen[$0], rank($0)) < (index.sizes[$1] - seen[$1], rank($1)) }!
    }

    private static let preferredRank = Dictionary(uniqueKeysWithValues: preferredOrder.enumerated().map { ($1, $0) })

    /// The tied language the metadata names: the same language and script, else the same language in its default
    /// script (a plain code in the table), else the same language in any script. Accepts BCP 47 and POSIX tags,
    /// ISO 639-2 codes and legacy codes (`ukr`, `en_US`, `zh-TW`, `iw`), resolved by the OS's `Locale.Language`.
    static func metadataMatch(_ metadata: String, among tied: [Int], index: LetterIndex) -> Int? {
        let trimmed = metadata.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !["und", "mul", "zxx", "mis"].contains(trimmed.lowercased()) else { return nil }
        let parts = Locale.Language(identifier: trimmed).maximalIdentifier.split(separator: "-").map(String.init)
        guard let language = parts.first, !language.isEmpty else { return nil }
        let script = parts.count > 1 && parts[1].count == 4 ? parts[1] : nil
        let codes = tied.map { index.languages[$0] }
        if let script, let i = codes.firstIndex(of: "\(language)-\(script)") { return tied[i] }
        let defaultScript = Locale.Language(identifier: language).script?.identifier
        if let i = codes.firstIndex(of: language), script == nil || defaultScript == script {
            return tied[i]
        }
        if let i = codes.firstIndex(where: { $0.split(separator: "-").first.map(String.init) == language }) {
            return tied[i]
        }
        return nil
    }
}

/// A set of languages, as positions in `LanguageAlphabets.table`.
nonisolated struct LanguageSet: Sendable, Hashable {
    static let capacity = 512
    private var bits = SIMD8<UInt64>(repeating: 0)

    var isEmpty: Bool { bits == .zero }

    var count: Int { (0..<8).reduce(0) { $0 + bits[$1].nonzeroBitCount } }

    func contains(_ language: Int) -> Bool { bits[language >> 6] & (1 << UInt64(language & 63)) != 0 }

    mutating func insert(_ language: Int) { bits[language >> 6] |= 1 << UInt64(language & 63) }

    func intersection(_ other: LanguageSet) -> LanguageSet {
        var result = self
        result.bits &= other.bits
        return result
    }

    func union(_ other: LanguageSet) -> LanguageSet {
        var result = self
        result.bits |= other.bits
        return result
    }

    func subtracting(_ other: LanguageSet) -> LanguageSet {
        var result = self
        result.bits &= ~other.bits
        return result
    }

    /// The positions in ascending order.
    var members: [Int] {
        var result: [Int] = []
        for lane in 0..<8 {
            var word = bits[lane]
            while word != 0 {
                result.append(lane << 6 + word.trailingZeroBitCount)
                word &= word - 1
            }
        }
        return result
    }
}

/// Every letter of `LanguageAlphabets` with the languages that have it. Built once.
///
/// A letter made of several scalars (`क्ष`, `ক্ষ`) also belongs to every alphabet that has all of its parts, since
/// such a text spells it the same way. Variants in `LetterLanguage.yieldsTo` share the union of their letters.
/// Letters point into a pool of distinct language sets, so the index stays small.
nonisolated final class LetterIndex: Sendable {
    struct Sample: Sendable {
        var counts: [String: Int] = [:]
        var total = 0
    }

    static let shared = LetterIndex(LanguageAlphabets.table, twins: LetterLanguage.yieldsTo)

    let languages: [String]
    let position: [String: Int]
    /// The number of letters in each alphabet, as indexed.
    let sizes: [Int]
    /// The distinct language sets; letters point into it.
    let sets: [LanguageSet]
    private let rarities: [Int]
    private let entries: [String: Int32]

    init(_ table: [(language: String, letters: String)], twins: [String: String] = [:]) {
        precondition(table.count <= LanguageSet.capacity)
        var raw: [String: LanguageSet] = [:]
        for (position, row) in table.enumerated() {
            for scalars in row.letters.unicodeScalars.split(separator: " ") {
                let letter = Self.normalized(String(String.UnicodeScalarView(scalars)))
                if letter.isEmpty || Self.isIgnored(letter) { continue }
                raw[letter, default: LanguageSet()].insert(position)
            }
        }
        // A letter of several scalars belongs to every alphabet that has all of its parts.
        for (letter, set) in raw where letter.unicodeScalars.count > 1 {
            var parts: LanguageSet?
            for scalar in letter.unicodeScalars {
                let part = raw[String(scalar)] ?? LanguageSet()
                parts = parts.map { $0.intersection(part) } ?? part
            }
            if let parts { raw[letter] = set.union(parts) }
        }
        let position = Dictionary(uniqueKeysWithValues: table.enumerated().map { ($1.language, $0) })
        // A twin with all its variants (nb, no, nn) is one class; a letter of any of them belongs to all of them.
        var classes: [Int: LanguageSet] = [:]
        for (variant, twin) in twins {
            guard let v = position[variant], let t = position[twin] else { continue }
            classes[t, default: LanguageSet()].insert(t)
            classes[t]!.insert(v)
        }

        var pool: [LanguageSet: Int32] = [:]
        var sets: [LanguageSet] = []
        var uses: [Int] = []
        var entries: [String: Int32] = [:]
        entries.reserveCapacity(raw.count)
        for (letter, letterSet) in raw {
            var set = letterSet
            for members in classes.values where !set.intersection(members).isEmpty { set = set.union(members) }
            if let id = pool[set] {
                entries[letter] = id
                uses[Int(id)] += 1
            } else {
                let id = Int32(sets.count)
                pool[set] = id
                sets.append(set)
                uses.append(1)
                entries[letter] = id
            }
        }
        var sizes = [Int](repeating: 0, count: table.count)
        for (set, count) in zip(sets, uses) {
            for language in set.members { sizes[language] += count }
        }
        languages = table.map(\.language)
        self.position = position
        self.sizes = sizes
        self.sets = sets
        rarities = sets.map(\.count)
        self.entries = entries
    }

    /// The pool position of a letter's language set, or nil when no alphabet has the letter.
    func set(of letter: String) -> Int? { entries[letter].map(Int.init) }

    /// The languages that have a letter.
    func languages(of letter: String) -> LanguageSet? { set(of: letter).map { sets[$0] } }

    /// How many alphabets have the letters of a pooled set: 1 = only one language.
    func rarity(_ set: Int) -> Int { rarities[set] }

    var letterCount: Int { entries.count }

    /// Apostrophe-like modifier letters (U+02B0–02FF), such as `ʼ` in the Ukrainian and Uzbek rows. Some books use
    /// them as the plain apostrophe, which would make an English text look Uzbek.
    static func isIgnored(_ letter: String) -> Bool {
        letter.unicodeScalars.count == 1 && (0x2B0...0x2FF).contains(letter.unicodeScalars.first!.value)
    }

    /// A Hebrew-script letter without its points and cantillation marks (U+0591–05C7): vocalized Hebrew is spelled
    /// with the same consonants, and the points must not make it look like Yiddish, whose alphabet lists pointed
    /// letters. Yiddish keeps its own letters `װ ױ ײ`.
    static func normalized(_ letter: String) -> String {
        guard let first = letter.unicodeScalars.first, (0x5D0...0x5F4).contains(first.value),
              letter.unicodeScalars.count > 1 else { return letter }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: letter.unicodeScalars.filter { !(0x591...0x5C7).contains($0.value) })
        return String(scalars)
    }

    /// The small Latin letters a to z, as the keys of the table.
    private static let latin: [String] = (0x61...0x7A).map { String(UnicodeScalar(UInt8($0))) }

    /// Counts the first `limit` known letters of the text.
    func sample(_ text: some StringProtocol, limit: Int) -> Sample {
        var sample = Sample()
        for character in text {
            if sample.total >= limit { break }
            if let ascii = character.asciiValue {
                // A Latin letter without marks, the most common case: its small form straight from a table.
                let small = ascii | 0x20
                guard small >= 0x61, small <= 0x7A else { continue }
                let key = Self.latin[Int(small - 0x61)]
                if entries[key] != nil {
                    sample.counts[key, default: 0] += 1
                    sample.total += 1
                }
                continue
            }
            guard let first = character.unicodeScalars.first, Self.isLetter(first) else { continue }
            var key = String(character).lowercased()
            if key.unicodeScalars.count > 1 { key = key.precomposedStringWithCanonicalMapping }
            if key.utf8.count == 3, key == "i\u{307}" { key = "i" }
            key = Self.normalized(key)
            if entries[key] != nil {
                sample.counts[key, default: 0] += 1
                sample.total += 1
                continue
            }
            // No alphabet has it whole: count the parts some alphabet has (the base letter of `ἀ`, `ḥ`).
            for scalar in key.decomposedStringWithCanonicalMapping.unicodeScalars where sample.total < limit {
                let part = String(scalar)
                guard entries[part] != nil else { continue }
                sample.counts[part, default: 0] += 1
                sample.total += 1
            }
        }
        return sample
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }
}
