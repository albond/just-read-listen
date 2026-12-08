import Foundation

/// The number of a chapter read from its title, in the ways books write it: "Chapter 12", "Розділ сорок перший",
/// "Розділ XII", "第一百零五章", "제 12 장", "12. The road", "الفصل ١٢".
public enum ChapterNumber {
    /// The chapter's number, or nil when the title has none.
    public static func of(_ title: String) -> Int? {
        let text = prepared(title)
        guard !text.isEmpty else { return nil }
        let eastAsian = eastAsianNumber(text)
        if let chapter = eastAsian.chapter { return chapter }
        if let found = korean(text) { return found }
        let scan = Scan(text)
        if let found = scan.afterWord(chapterWords) { return found }
        if let found = leading(text) { return found }
        if let found = scan.afterWord(partWords) { return found }
        return eastAsian.part
    }

    // MARK: Preparing the text

    /// The title in one composed form, without direction marks, with every kind of figure turned into ASCII
    /// digits, and trimmed.
    static func prepared(_ title: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in title.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF, 0x061C:
                continue
            case 0x0660...0x0669: scalars.append(digit(scalar.value - 0x0660))
            case 0x06F0...0x06F9: scalars.append(digit(scalar.value - 0x06F0))
            case 0x0966...0x096F: scalars.append(digit(scalar.value - 0x0966))
            case 0xFF10...0xFF19: scalars.append(digit(scalar.value - 0xFF10))
            default: scalars.append(scalar)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func digit(_ value: UInt32) -> Unicode.Scalar { Unicode.Scalar(0x30 + value)! }

    // MARK: Chinese, Japanese and Korean

    /// "第十二章" and the like: the number of a chapter mark (章, 回, 节, 話) and of a part mark (卷, 部, 篇).
    static func eastAsianNumber(_ text: String) -> (chapter: Int?, part: Int?) {
        guard text.contains("第") else { return (nil, nil) }
        var part: Int?
        for match in text.matches(of: eastAsianPattern) {
            guard let value = chineseNumber(String(match.output.1)) else { continue }
            if "章回节節話话集".contains(match.output.2) { return (value, part) }
            if part == nil { part = value }
        }
        return (nil, part)
    }

    nonisolated(unsafe) private static let eastAsianPattern =
        /第\s*([0-9零〇一二两兩三四五六七八九十百千万萬壹贰貳叁參肆伍陆陸柒捌玖拾佰仟]+)\s*([章回节節話话集卷部篇])/

    /// "十二" is 12, "一百零五" 105, "两千三百" 2300, "1810" 1810.
    static func chineseNumber(_ text: String) -> Int? {
        if let plain = Int(text) { return plain }
        var total = 0, section = 0, digit = 0
        var any = false
        for character in text {
            if let value = chineseDigits[character] {
                digit = value
                any = true
            } else if let unit = chineseUnits[character] {
                section += (digit == 0 ? 1 : digit) * unit
                digit = 0
                any = true
            } else if character == "万" || character == "萬" {
                total += (section + digit) * 10_000
                section = 0
                digit = 0
                any = true
            } else if character.isNumber, let value = character.wholeNumberValue {
                // Figures mixed with characters, as "1百": rare, read figure by figure.
                digit = digit * 10 + value
                any = true
            } else {
                return nil
            }
        }
        return any ? total + section + digit : nil
    }

    private static let chineseDigits: [Character: Int] = [
        "零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "两": 2, "兩": 2, "贰": 2, "貳": 2, "三": 3, "叁": 3, "參": 3,
        "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6, "陆": 6, "陸": 6, "七": 7, "柒": 7, "八": 8, "捌": 8, "九": 9, "玖": 9,
    ]
    private static let chineseUnits: [Character: Int] = ["十": 10, "拾": 10, "百": 100, "佰": 100, "千": 1000, "仟": 1000]

    /// "제 12 장", "제12화", "12화", "12장".
    static func korean(_ text: String) -> Int? {
        guard let match = text.firstMatch(of: koreanPattern) else { return nil }
        return Int(match.output.1)
    }

    nonisolated(unsafe) private static let koreanPattern = /(?:^|[^\p{L}\p{N}])(?:제\s*)?([0-9]{1,6})\s*(?:장|화)(?!\p{L})/

    // MARK: A number the title starts with

    /// "12. The road", "0012 The road", "12 - The road", "№ 12": the number must stand alone, so "1st" and
    /// "12th night" are not read.
    static func leading(_ text: String) -> Int? {
        guard let match = text.prefixMatch(of: leadingPattern) else { return nil }
        return Int(match.output.1)
    }

    // A number with a sign after it ("100% sure", "3°") counts nothing.
    nonisolated(unsafe) private static let leadingPattern = /(?:[№#]\s*)?([0-9]{1,6})(?![\p{L}\p{N}%‰°$€£])/

    // MARK: Heading words

    /// Words that start a chapter, in lower case, longest first so "chapter" is tried before "chap" and "ch".
    static let chapterWords = [
        "chapitre", "capítulo", "capitulo", "capitolo", "hoofdstuk", "rozdział", "rozdzial", "разьдзел", "раздзел",
        "kapitel", "chapter", "розділ", "глава", "bölüm", "bolum", "الفصل", "розд", "разд", "chap", "فصل", "гл", "ch",
    ].sorted { $0.count > $1.count }

    /// Words of a larger division: read only when the title names no chapter.
    static let partWords = [
        "частина", "частка", "partie", "volume", "книга", "кніга", "часть", "teil", "part", "book", "vol", "том",
    ].sorted { $0.count > $1.count }

    /// The title as characters, in lower case and as written, to find words and the numbers after them.
    struct Scan {
        let lower: [Character]
        let original: [Character]

        init(_ text: String) {
            original = Array(text)
            lower = original.map { character in String(character).lowercased().first ?? character }
        }

        /// The number after the first of `words` that has one.
        func afterWord(_ words: [String]) -> Int? {
            let patterns = words.map(Array.init)
            for start in lower.indices where start == 0 || !lower[start - 1].isLetter {
                for word in patterns where matches(word, at: start) {
                    let end = start + word.count
                    guard end == lower.count || !lower[end].isLetter else { continue }
                    if let found = number(at: end, afterHeading: String(lower[start..<end])) { return found }
                }
            }
            return nil
        }

        private func matches(_ word: [Character], at start: Int) -> Bool {
            guard start + word.count <= lower.count else { return false }
            return word.indices.allSatisfy { lower[start + $0] == word[$0] }
        }

        /// The number that follows a heading word: figures, a Roman numeral or words.
        private func number(at start: Int, afterHeading heading: String) -> Int? {
            var at = skipSeparators(from: start)
            // "Chapter No. 5", "Kapitel Nr. 5".
            if at + 2 < lower.count, ["no", "nr"].contains(String(lower[at..<(at + 2)])), lower[at + 2] == "." {
                at = skipSeparators(from: at + 3)
            }
            guard at < lower.count else { return nil }
            if lower[at].isASCII, lower[at].isNumber {
                var end = at
                while end < lower.count, lower[end].isASCII, lower[end].isNumber { end += 1 }
                guard end - at <= 6 else { return nil }
                return Int(String(lower[at..<end]))
            }
            guard lower[at].isLetter else { return nil }
            return roman(at: at) ?? NumberWords.value(of: tokens(from: at), afterHeading: heading)
        }

        private func skipSeparators(from start: Int) -> Int {
            var at = start
            while at < lower.count, lower[at].isWhitespace || ".:#№-–—_".contains(lower[at]) { at += 1 }
            return at
        }

        /// A whole, valid Roman numeral in one case ("XII", "xii", not "Mix"). A lone "I" counts only at the end
        /// or before a mark, never in "Chapter I knew".
        private func roman(at start: Int) -> Int? {
            var end = start
            while end < lower.count, lower[end].isLetter { end += 1 }
            let word = String(original[start..<end])
            guard word == word.uppercased() || word == word.lowercased() else { return nil }
            guard let value = Roman.value(String(lower[start..<end])) else { return nil }
            if value == 1 {
                var next = end
                while next < lower.count, lower[next].isWhitespace { next += 1 }
                if next < lower.count, lower[next].isLetter || lower[next].isNumber { return nil }
            }
            return value
        }

        /// Words from `start` on, split at spaces and hyphens, until any other mark.
        private func tokens(from start: Int) -> [String] {
            var result: [String] = []
            var word = ""
            for character in lower[start...] {
                if character.isLetter || "'’ʼ`".contains(character) {
                    word.append(character)
                } else if character.isWhitespace || "-‐–—".contains(character) {
                    if !word.isEmpty { result.append(word); word = "" }
                } else {
                    break
                }
                if result.count >= 10 { break }
            }
            if !word.isEmpty { result.append(word) }
            return result
        }
    }

    // MARK: Roman numerals

    enum Roman {
        /// The value of a valid Roman numeral in lower case, I to MMMM.
        static func value(_ text: String) -> Int? {
            guard !text.isEmpty, text.wholeMatch(of: pattern) != nil else { return nil }
            let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100, "d": 500, "m": 1000]
            let digits = text.compactMap { values[$0] }
            var total = 0
            for (index, value) in digits.enumerated() {
                if index + 1 < digits.count, digits[index + 1] > value { total -= value } else { total += value }
            }
            return total > 0 ? total : nil
        }

        nonisolated(unsafe) private static let pattern = /m{0,4}(?:cm|cd|d?c{0,3})(?:xc|xl|l?x{0,3})(?:ix|iv|v?i{0,3})/
    }

    // MARK: Numbers in words

    enum NumberWords {
        enum Kind { case unit, teen, tens, hundreds, hundred, thousand }

        struct Word {
            var value: Int
            var kind: Kind
            var ordinal: Bool
        }

        /// The number the words start with, up to 9999: "forty-one", "one hundred and five", "сорок перший",
        /// "сто двадцять п'ятий", "дві тисячі триста", "сотий". Nil when the first word is not a number.
        static func value(of tokens: [String], afterHeading heading: String = "") -> Int? {
            let words = tokens.map(normalised)
            let belarusianFeminine = ["частка", "кніга"].contains(heading)
            var total = 0, group = 0
            var used = false
            var index = 0
            scan: while index < words.count {
                let token = words[index]
                let next = index + 1 < words.count ? word(words[index + 1], belarusianFeminine: belarusianFeminine) : nil
                if token == "and", used, next != nil {
                    index += 1
                    continue
                }
                if token == "a", !used, let next, next.kind == .hundred || next.kind == .thousand {
                    group = 1
                    used = true
                    index += 1
                    continue
                }
                guard let found = word(token, belarusianFeminine: belarusianFeminine) else { break }
                switch found.kind {
                case .unit:
                    guard group % 10 == 0, group % 100 == 0 || group % 100 >= 20 else { break scan }
                    group += found.value
                case .teen, .tens:
                    guard group % 100 == 0 else { break scan }
                    group += found.value
                case .hundreds:
                    guard group == 0 else { break scan }
                    group = found.value
                case .hundred:
                    guard group < 10 else { break scan }
                    group = max(group, 1) * 100
                case .thousand:
                    guard total == 0, group < 10 else { break scan }
                    total = max(group, 1) * 1000
                    group = 0
                }
                used = true
                index += 1
                if found.ordinal { break }
            }
            guard used, total + group > 0, total + group <= 9999 else { return nil }
            return total + group
        }

        static func normalised(_ token: String) -> String {
            var result = ""
            for character in token {
                switch character {
                case "’", "ʼ", "`": result.append("'")
                case "ё": result.append("е")
                default: result.append(character)
                }
            }
            return result
        }

        static func word(_ token: String, belarusianFeminine: Bool = false) -> Word? {
            if let cardinal = cardinals[token] { return Word(value: cardinal.0, kind: cardinal.1, ordinal: false) }
            if let ordinal = englishOrdinals[token] { return Word(value: ordinal.0, kind: ordinal.1, ordinal: true) }
            if belarusianSecondForms.contains(token) || (belarusianFeminine && ["другая", "другой", "другую"].contains(token)) {
                return Word(value: 2, kind: .unit, ordinal: true)
            }
            for (stems, endings) in [
                (eastSlavicStems, eastSlavicEndings),
                (ukrainianStems, ukrainianEndings),
                (belarusianStems, belarusianEndings),
            ] {
                for (stem, value) in stems where token.hasPrefix(stem) && endings.contains(String(token.dropFirst(stem.count))) {
                    return Word(value: value.0, kind: value.1, ordinal: true)
                }
            }
            return nil
        }

        private static func kind(_ value: Int) -> Kind {
            switch value {
            case 1...9: .unit
            case 10...19: .teen
            case 20...99: .tens
            default: .hundreds
            }
        }

        private static func table(_ pairs: [(String, Int)]) -> [String: (Int, Kind)] {
            Dictionary(pairs.map { ($0.0, ($0.1, kind($0.1))) }, uniquingKeysWith: { first, _ in first })
        }

        private static let cardinals: [String: (Int, Kind)] = {
            var found = table([
                // English
                ("one", 1), ("two", 2), ("three", 3), ("four", 4), ("five", 5), ("six", 6), ("seven", 7), ("eight", 8),
                ("nine", 9), ("ten", 10), ("eleven", 11), ("twelve", 12), ("thirteen", 13), ("fourteen", 14),
                ("fifteen", 15), ("sixteen", 16), ("seventeen", 17), ("eighteen", 18), ("nineteen", 19), ("twenty", 20),
                ("thirty", 30), ("forty", 40), ("fifty", 50), ("sixty", 60), ("seventy", 70), ("eighty", 80), ("ninety", 90),
                // East Slavic
                ("один", 1), ("одна", 1), ("одно", 1), ("два", 2), ("две", 2), ("три", 3), ("четыре", 4), ("пять", 5),
                ("шесть", 6), ("семь", 7), ("восемь", 8), ("девять", 9), ("десять", 10), ("одиннадцать", 11),
                ("двенадцать", 12), ("тринадцать", 13), ("четырнадцать", 14), ("пятнадцать", 15), ("шестнадцать", 16),
                ("семнадцать", 17), ("восемнадцать", 18), ("девятнадцать", 19), ("двадцать", 20), ("тридцать", 30),
                ("сорок", 40), ("пятьдесят", 50), ("шестьдесят", 60), ("семьдесят", 70), ("восемьдесят", 80),
                ("девяносто", 90), ("сто", 100), ("двести", 200), ("триста", 300), ("четыреста", 400), ("пятьсот", 500),
                ("шестьсот", 600), ("семьсот", 700), ("восемьсот", 800), ("девятьсот", 900),
                // Ukrainian
                ("одне", 1), ("дві", 2), ("чотири", 4), ("п'ять", 5), ("шість", 6), ("сім", 7), ("вісім", 8),
                ("дев'ять", 9), ("одинадцять", 11), ("дванадцять", 12), ("тринадцять", 13), ("чотирнадцять", 14),
                ("п'ятнадцять", 15), ("шістнадцять", 16), ("сімнадцять", 17), ("вісімнадцять", 18),
                ("дев'ятнадцять", 19), ("двадцять", 20), ("тридцять", 30), ("п'ятдесят", 50), ("шістдесят", 60),
                ("сімдесят", 70), ("вісімдесят", 80), ("дев'яносто", 90), ("двісті", 200), ("чотириста", 400),
                ("п'ятсот", 500), ("шістсот", 600), ("сімсот", 700), ("вісімсот", 800), ("дев'ятсот", 900),
                // Belarusian
                ("адзін", 1), ("адна", 1), ("адно", 1), ("дзве", 2), ("тры", 3), ("чатыры", 4), ("пяць", 5),
                ("шэсць", 6), ("сем", 7), ("восем", 8), ("дзевяць", 9), ("дзесяць", 10), ("адзінаццаць", 11),
                ("дванаццаць", 12), ("трынаццаць", 13), ("чатырнаццаць", 14), ("пятнаццаць", 15), ("шаснаццаць", 16),
                ("сямнаццаць", 17), ("васямнаццаць", 18), ("дзевятнаццаць", 19), ("дваццаць", 20), ("трыццаць", 30),
                ("сорак", 40), ("пяцьдзясят", 50), ("шэсцьдзясят", 60), ("семдзесят", 70), ("восемдзесят", 80),
                ("дзевяноста", 90), ("дзвесце", 200), ("трыста", 300), ("чатырыста", 400), ("пяцьсот", 500),
                ("шэсцьсот", 600), ("семсот", 700), ("восемсот", 800), ("дзевяцьсот", 900),
            ])
            found["hundred"] = (100, .hundred)
            for word in ["thousand", "тысяча", "тысячи", "тысяч", "тисяча", "тисячі", "тисяч", "тысячы"] { found[word] = (1000, .thousand) }
            return found
        }()

        private static let englishOrdinals: [String: (Int, Kind)] = {
            var found = table([
                ("first", 1), ("second", 2), ("third", 3), ("fourth", 4), ("fifth", 5), ("sixth", 6), ("seventh", 7),
                ("eighth", 8), ("ninth", 9), ("tenth", 10), ("eleventh", 11), ("twelfth", 12), ("thirteenth", 13),
                ("fourteenth", 14), ("fifteenth", 15), ("sixteenth", 16), ("seventeenth", 17), ("eighteenth", 18),
                ("nineteenth", 19), ("twentieth", 20), ("thirtieth", 30), ("fortieth", 40), ("fiftieth", 50),
                ("sixtieth", 60), ("seventieth", 70), ("eightieth", 80), ("ninetieth", 90),
            ])
            found["hundredth"] = (100, .hundred)
            found["thousandth"] = (1000, .thousand)
            return found
        }()

        /// Ordinal stems, longest first so "п'ятнадцят" is tried before "п'ят".
        private static func stems(_ pairs: [(String, Int)]) -> [(String, (Int, Kind))] {
            pairs.map { ($0.0, ($0.1, $0.1 == 1000 ? Kind.thousand : kind($0.1))) }.sorted { $0.0.count > $1.0.count }
        }

        private static let eastSlavicStems = stems([
            ("перв", 1), ("втор", 2), ("трет", 3), ("четверт", 4), ("пят", 5), ("шест", 6), ("седьм", 7), ("восьм", 8),
            ("девят", 9), ("десят", 10), ("одиннадцат", 11), ("двенадцат", 12), ("тринадцат", 13), ("четырнадцат", 14),
            ("пятнадцат", 15), ("шестнадцат", 16), ("семнадцат", 17), ("восемнадцат", 18), ("девятнадцат", 19),
            ("двадцат", 20), ("тридцат", 30), ("сороков", 40), ("пятидесят", 50), ("шестидесят", 60), ("семидесят", 70),
            ("восьмидесят", 80), ("девяност", 90), ("сот", 100), ("двухсот", 200), ("трехсот", 300), ("четырехсот", 400),
            ("пятисот", 500), ("шестисот", 600), ("семисот", 700), ("восьмисот", 800), ("девятисот", 900), ("тысячн", 1000),
        ])

        private static let ukrainianStems = stems([
            ("перш", 1), ("друг", 2), ("трет", 3), ("четверт", 4), ("п'ят", 5), ("шост", 6), ("сьом", 7), ("восьм", 8),
            ("дев'ят", 9), ("десят", 10), ("одинадцят", 11), ("дванадцят", 12), ("тринадцят", 13), ("чотирнадцят", 14),
            ("п'ятнадцят", 15), ("шістнадцят", 16), ("сімнадцят", 17), ("вісімнадцят", 18), ("дев'ятнадцят", 19),
            ("двадцят", 20), ("тридцят", 30), ("сороков", 40), ("п'ятдесят", 50), ("шістдесят", 60), ("сімдесят", 70),
            ("вісімдесят", 80), ("дев'яност", 90), ("сот", 100), ("двохсот", 200), ("трьохсот", 300), ("чотирьохсот", 400),
            ("п'ятисот", 500), ("шестисот", 600), ("шістсот", 600), ("семисот", 700), ("сімсот", 700), ("восьмисот", 800),
            ("дев'ятисот", 900), ("тисячн", 1000),
        ])

        private static let eastSlavicEndings: Set<String> = [
            "ый", "ий", "ой", "ая", "яя", "ое", "ее", "ья", "ье", "ьи", "ей", "ого", "его", "ому", "ему", "ым", "им", "ую",
            "юю", "ые", "ие", "ых", "их", "ом", "ем", "ою", "ьего", "ьему", "ьей", "ьим", "ью",
        ]

        private static let ukrainianEndings: Set<String> = [
            "ий", "а", "е", "ого", "ому", "ім", "ій", "у", "і", "их", "ої", "ою", "им", "ими", "я", "є", "ього", "ьому",
        ]

        // Kept separate from `belarusianStems` so Russian "Глава другая" ("another chapter") stays nil.
        private static let belarusianSecondForms: Set<String> = [
            "другі", "другое", "другога", "другому", "другім", "другія", "другіх", "другімі",
        ]

        private static let belarusianStems = stems([
            ("перш", 1), ("трэц", 3), ("чацверт", 4), ("пят", 5), ("шост", 6), ("сем", 7), ("восьм", 8),
            ("дзявят", 9), ("дзясят", 10), ("адзінаццат", 11), ("дванаццат", 12), ("трынаццат", 13),
            ("чатырнаццат", 14), ("пятнаццат", 15), ("шаснаццат", 16), ("сямнаццат", 17), ("васямнаццат", 18),
            ("дзевятнаццат", 19), ("дваццат", 20), ("трыццат", 30), ("саракав", 40), ("пяцідзясят", 50),
            ("шасцідзясят", 60), ("сямідзясят", 70), ("васьмідзясят", 80), ("дзевяност", 90), ("сот", 100),
            ("двухсот", 200), ("трохсот", 300), ("чатырохсот", 400), ("пяцісот", 500), ("шасцісот", 600),
            ("сямісот", 700), ("васьмісот", 800), ("дзевяцісот", 900), ("тысячн", 1000),
        ])

        private static let belarusianEndings: Set<String> = [
            "ы", "і", "ая", "яя", "ае", "яе", "ое", "ага", "яга", "ога", "аму", "яму", "ому", "ым", "ім", "ую", "юю",
            "ыя", "ія", "ых", "іх", "ай", "яй", "ой", "аю", "ою",
        ]
    }
}
