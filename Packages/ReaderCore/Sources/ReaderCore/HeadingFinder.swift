import Foundation
import Synchronization

/// One language's pattern for a chapter heading line, with the cheap check run before it.
struct HeadingPattern: Sendable {
    /// An ICU pattern for a whole line, matched case-insensitively.
    let source: String
    /// Up to three first letters, lower case, that a heading word of the pattern may begin with.
    let starts: Set<String>
    /// Any letter may begin a heading, so `starts` says nothing.
    let anyLetter: Bool
    /// The script has no capital letters, so the pattern cannot tell a title from running text: a match
    /// counts only among enough headings of its kind (see `AutoContents.headingLines`).
    let caseless: Bool
}

/// Finds chapter heading lines by the patterns of the languages a book is in: the book's own, English
/// always (translations keep "Chapter 12"), and Russian for every Cyrillic book (translations into Ukrainian,
/// Belarusian or Kazakh keep "Глава"). Each pattern is compiled once, on first use.
public struct HeadingFinder: Sendable {
    /// The languages whose patterns run, in order.
    public let languages: [String]

    /// A heading line found by a pattern.
    public struct Match: Sendable, Equatable {
        /// The language of the pattern that matched.
        public var language: String
        /// The pattern needs a run of headings of its kind (see `HeadingPattern.caseless`).
        public var caseless: Bool
    }

    /// Every language with a pattern.
    public static var known: [String] { HeadingPattern.all.keys.sorted() }

    /// The patterns of `languages` that exist, each once, in order.
    public init(languages: [String]) {
        var seen = Set<String>()
        self.languages = languages.filter { HeadingPattern.all[$0] != nil && seen.insert($0).inserted }
    }

    /// The patterns for a book whose text `sample` is: the language the letters show (the metadata
    /// language settling a tie), the metadata language, English, and Russian when the text is Cyrillic.
    public init(sample: String, metadata: String?) {
        let detected = LetterLanguage.detect(sample, metadata: metadata, options: .forBook(metadata: metadata))?.language
        var letters = 0, cyrillic = 0
        for scalar in sample.unicodeScalars where scalar.properties.isAlphabetic {
            letters += 1
            if (0x0400...0x052F).contains(scalar.value) { cyrillic += 1 }
        }
        self.init(languages: Self.languages(detected: detected, metadata: metadata, cyrillic: cyrillic * 2 > letters))
    }

    /// The pattern languages for a detected language and a metadata tag, in order.
    public static func languages(detected: String?, metadata: String?, cyrillic: Bool) -> [String] {
        var list: [String] = []
        for code in [detected, metadata].compactMap({ $0 }) { list += family(code) }
        list.append("en")
        if cyrillic { list += ["ru", "uk", "be"] }
        return list
    }

    /// A language and those its text is easily taken for, whose headings look alike: Danish and Norwegian,
    /// Indonesian and Malay, Croatian and Serbian, both Chinese scripts.
    static func family(_ code: String) -> [String] {
        let lower = code.lowercased().replacingOccurrences(of: "_", with: "-")
        let base = String(lower.prefix { $0 != "-" })
        switch base {
        case "zh", "yue": return ["zh-Hans", "zh-Hant"]
        case "nb", "nn", "no", "da": return ["nb", "da"]
        case "id", "in", "ms": return ["id", "ms"]
        case "hr", "bs", "sr", "sh": return ["hr", "sr"]
        case "iw": return ["he"]
        default: return [base]
        }
    }

    /// The pattern that finds `line` a heading, or nil. Only lines up to `AutoContents.longestHeading`
    /// characters are headings.
    public func match(_ line: String) -> Match? {
        guard !line.isEmpty, line.count <= AutoContents.longestHeading, !languages.isEmpty else { return nil }
        let text = Self.normalised(line)
        // One word and a full stop is a sentence ("Foreword.", "Loppu."), not a heading.
        if text.hasSuffix("."), !text.contains(where: { $0.isWhitespace || $0.isNumber }) { return nil }
        guard let gate = Gate(text) else { return nil }
        var unwrapped: String?
        for language in languages {
            guard let pattern = HeadingPattern.all[language], gate.admits(pattern) else { continue }
            let regex = Self.compiled(language)
            if regex.matches(text), !Self.runsOn(text, regex: regex) {
                return Match(language: language, caseless: pattern.caseless)
            }
            // "【第三章】夜袭", "[Том 1] Розділ 3": the bracket pair is read as a space.
            if unwrapped == nil { unwrapped = Self.unwrapped(text) ?? "" }
            if let unwrapped, !unwrapped.isEmpty, regex.matches(unwrapped), !Self.runsOn(unwrapped, regex: regex) {
                return Match(language: language, caseless: pattern.caseless)
            }
        }
        return nil
    }

    /// A heading word and its number, then a space and a word in lower case, is running text ("Tom 2 zawiera
    /// mapy.", "Bölüm 3 öğrencileri geldi."), unless that word starts another heading ("Том 1 розділ 5").
    /// Scripts without capitals have no lower case, so this never applies to them.
    static func runsOn(_ text: String, regex: Compiled) -> Bool {
        guard let letter = text.firstIndex(where: \.isLetter), var end = text[letter...].firstIndex(where: \.isNumber) else { return false }
        // The whole number: "12", "12.5", "101-102".
        while end < text.endIndex {
            if text[end].isNumber {
                end = text.index(after: end)
            } else if ".,-–—".contains(text[end]), text.index(after: end) < text.endIndex, text[text.index(after: end)].isNumber {
                end = text.index(after: end)
            } else {
                break
            }
        }
        guard end < text.endIndex, text[end].isWhitespace else { return false }
        let rest = text[end...].drop(while: \.isWhitespace)
        guard let next = rest.first, next.isLowercase else { return false }
        return !regex.matches(String(rest))
    }

    /// The first word of a line, lower case: its letters and marks after anything else at its start ("ep" of
    /// "EP.15 Title", "अध्याय" of "अध्याय-3"). Headings with the same first word are of one kind.
    static func firstWord(_ line: String) -> String {
        let scalars = normalised(line).unicodeScalars.drop { !Gate.isWordScalar($0) }
        return String(String.UnicodeScalarView(scalars.prefix { Gate.isWordScalar($0) })).lowercased()
    }

    // MARK: Normalising

    /// The line as the patterns expect it: NFC, full-width digits as ASCII ones, the ideographic space as a
    /// space, no zero-width joiners, no Arabic vowel marks or tatweel. The text shown is never changed.
    static func normalised(_ line: String) -> String {
        // Most lines need nothing: no combining mark to compose, nothing to replace or drop.
        let needed = line.unicodeScalars.contains { scalar in
            switch scalar.value {
            case ..<0x0300: false
            case 0x0640, 0x064B...0x0652, 0x1100...0x11FF, 0x200C, 0x200D, 0x3000, 0xFF10...0xFF19: true
            // Greek and Cyrillic letters, punctuation and CJK ideographs, which never compose, are passed quickly.
            case 0x0370...0x0482, 0x048A...0x052F, 0x2010...0x205F, 0x4E00...0x9FFF: false
            default: scalar.properties.canonicalCombiningClass != .notReordered || scalar.properties.generalCategory == .spacingMark
            }
        }
        guard needed else { return line }
        var scalars = String.UnicodeScalarView()
        for scalar in line.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: scalars.append(Unicode.Scalar(scalar.value - 0xFF10 + 0x30)!)
            case 0x3000: scalars.append(" ")
            case 0x200C, 0x200D, 0x0640, 0x064B...0x0652: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static let brackets: [Character: Character] = [
        "【": "】", "[": "]", "《": "》", "「": "」", "『": "』", "(": ")", "（": "）", "〈": "〉", "<": ">",
    ]

    /// The line with a leading bracket pair taken away, its closing bracket read as a space; nil without one.
    static func unwrapped(_ text: String) -> String? {
        guard let open = text.first, let close = brackets[open], let end = text.firstIndex(of: close) else { return nil }
        let inner = text[text.index(after: text.startIndex)..<end]
        let rest = text[text.index(after: end)...]
        let joined = (inner + " " + rest).trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? nil : joined
    }

    // MARK: The quick check

    /// What the start of a line says about which patterns can match it.
    private struct Gate {
        /// A digit or numeral starts the line, or a word of Roman numerals: every pattern may match.
        var open = false
        /// The first one, two and three letters of the first word, lower case.
        var prefixes: [String] = []

        init?(_ text: String) {
            // Brackets, quotes, dashes and marks before the heading are passed over.
            let scalars = text.unicodeScalars.drop { !Self.isWordScalar($0) && $0.properties.numericType == nil }
            guard let first = scalars.first else { return nil }
            if first.properties.numericType != nil {
                open = true
                return
            }
            let word = scalars.prefix { Self.isWordScalar($0) }
            if word.allSatisfy({ Self.roman.contains($0) }) {
                open = true
                return
            }
            let lower = String(String.UnicodeScalarView(word.prefix(3))).lowercased().unicodeScalars
            var prefix = String.UnicodeScalarView()
            for scalar in lower.prefix(3) {
                prefix.append(scalar)
                prefixes.append(String(prefix))
            }
        }

        func admits(_ pattern: HeadingPattern) -> Bool {
            open || pattern.anyLetter || prefixes.contains { pattern.starts.contains($0) }
        }

        static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark: true
            default: false
            }
        }

        static let roman = Set("IVXLCDMivxlcdmІХіх".unicodeScalars)
    }

    // MARK: Compiling

    /// A compiled pattern; `NSRegularExpression` is immutable and safe to share.
    final class Compiled: @unchecked Sendable {
        let regex: NSRegularExpression?

        init(_ source: String) {
            regex = try? NSRegularExpression(pattern: source, options: [.caseInsensitive])
        }

        func matches(_ text: String) -> Bool {
            guard let regex else { return false }
            let range = NSRange(text.startIndex..., in: text)
            return regex.firstMatch(in: text, options: [.anchored], range: range) != nil
        }
    }

    private static let cache = Mutex<[String: Compiled]>([:])

    /// The compiled pattern of a language, compiled the first time it is asked for.
    static func compiled(_ language: String) -> Compiled {
        if let found = cache.withLock({ $0[language] }) { return found }
        let made = Compiled(HeadingPattern.all[language]?.source ?? "")
        return cache.withLock { cache in
            if let found = cache[language] { return found }
            cache[language] = made
            return made
        }
    }
}
