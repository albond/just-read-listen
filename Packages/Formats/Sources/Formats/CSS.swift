import Foundation
import ReaderCore
import Synchronization

/// What one rule or one `style` attribute asks for. `nil` means the property is not mentioned.
struct StyleDeclarations: Sendable, Equatable {
    enum Size: Sendable, Equatable {
        /// A multiple of the parent's size: `em`, percent, `smaller`, `larger`.
        case relative(Double)
        /// A multiple of the reader's size: `px`, `pt`, keywords.
        case absolute(Double)
    }

    enum Display: Sendable, Equatable {
        case none, block, inline
    }

    var bold: Bool?
    var italic: Bool?
    var underline: Bool?
    var size: Size?
    var family: [String]?
    var align: TextAlign?
    /// First-line indent in ems.
    var indent: Double?
    var marginLeft: Inset?
    var marginRight: Inset?
    var paddingLeft: Inset?
    var paddingRight: Inset?
    var marginTop: Double?
    var marginBottom: Double?
    var paddingTop: Double?
    var paddingBottom: Double?
    var display: Display?
    /// `visibility: hidden`.
    var hidden: Bool?
    /// 1 for `vertical-align: super`, -1 for `sub`, 0 for `baseline`.
    var raised: Int?
    /// False when the list is told to show no markers.
    var marker: Bool?
    /// `text-decoration: line-through`.
    var strike: Bool?
    /// `font-variant: small-caps`.
    var smallCaps: Bool?
    /// `direction`.
    var direction: TextDirection?

    init() {}

    /// Parses the inside of a rule or a `style` attribute.
    init(css: some StringProtocol) {
        let text = Substring(css)
        let bytes = text.utf8
        var start = bytes.startIndex
        var index = start
        var quote: UInt8 = 0
        var depth = 0
        while index != bytes.endIndex {
            let byte = bytes[index]
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == 0x22 || byte == 0x27 {
                quote = byte
            } else if byte == 0x28 {
                depth += 1
            } else if byte == 0x29 {
                depth = max(0, depth - 1)
            } else if byte == 0x3B, depth == 0 {
                set(text[start..<index])
                start = bytes.index(after: index)
            }
            index = bytes.index(after: index)
        }
        set(text[start...])
    }

    var isEmpty: Bool { self == StyleDeclarations() }

    /// Lays `other` over this: whatever it mentions wins.
    mutating func merge(_ other: StyleDeclarations) {
        if let value = other.bold { bold = value }
        if let value = other.italic { italic = value }
        if let value = other.underline { underline = value }
        if let value = other.size { size = value }
        if let value = other.family { family = value }
        if let value = other.align { align = value }
        if let value = other.indent { indent = value }
        if let value = other.marginLeft { marginLeft = value }
        if let value = other.marginRight { marginRight = value }
        if let value = other.paddingLeft { paddingLeft = value }
        if let value = other.paddingRight { paddingRight = value }
        if let value = other.marginTop { marginTop = value }
        if let value = other.marginBottom { marginBottom = value }
        if let value = other.paddingTop { paddingTop = value }
        if let value = other.paddingBottom { paddingBottom = value }
        if let value = other.display { display = value }
        if let value = other.hidden { hidden = value }
        if let value = other.raised { raised = value }
        if let value = other.marker { marker = value }
        if let value = other.strike { strike = value }
        if let value = other.smallCaps { smallCaps = value }
        if let value = other.direction { direction = value }
    }

    private mutating func set(_ declaration: Substring) {
        guard let colon = declaration.firstIndex(of: ":") else { return }
        let name = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var raw = declaration[declaration.index(after: colon)...]
        if let bang = raw.firstIndex(of: "!") { raw = raw[..<bang] }
        let original = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !original.isEmpty else { return }
        let value = original.lowercased()
        switch name {
        case "font-weight":
            bold = Self.weight(value)
        case "font-style":
            if value == "italic" || value.hasPrefix("oblique") { italic = true } else if value == "normal" { italic = false }
        case "text-decoration", "text-decoration-line":
            let words = value.split(separator: " ")
            if words.contains("underline") { underline = true } else if words.contains("none") { underline = false }
            if words.contains("line-through") { strike = true } else if words.contains("none") { strike = false }
        case "font-size":
            if let parsed = Self.fontSize(Substring(value), bareNumbers: true) { size = parsed }
        case "font":
            setFont(original)
        case "font-family":
            if let names = Self.families(original) { family = names }
        case "text-align":
            switch value {
            case "left", "start", "-webkit-left", "-moz-left": align = .left
            case "right", "end", "-webkit-right", "-moz-right": align = .right
            case "center", "-webkit-center", "-moz-center": align = .center
            case "justify": align = .justify
            default: break
            }
        case "text-indent":
            let first = value.split(separator: " ").first ?? ""
            switch Self.length(first) {
            case .em(let em): indent = em
            case .percent(let percent): indent = max(-3, min(3, percent / 100 * 20))
            case nil: break
            }
        case "margin":
            let sides = Self.sides(value)
            if let top = sides.top { marginTop = top }
            if let bottom = sides.bottom { marginBottom = bottom }
            if let left = sides.left { marginLeft = left }
            if let right = sides.right { marginRight = right }
        case "padding":
            let sides = Self.sides(value)
            if let top = sides.top { paddingTop = top }
            if let bottom = sides.bottom { paddingBottom = bottom }
            if let left = sides.left { paddingLeft = left }
            if let right = sides.right { paddingRight = right }
        case "margin-left", "margin-inline-start", "-webkit-margin-start":
            if let inset = Self.horizontal(Substring(value)) { marginLeft = inset }
        case "margin-right", "margin-inline-end", "-webkit-margin-end":
            if let inset = Self.horizontal(Substring(value)) { marginRight = inset }
        case "margin-top", "margin-block-start", "-webkit-margin-before":
            if let space = Self.vertical(Substring(value)) { marginTop = space }
        case "margin-bottom", "margin-block-end", "-webkit-margin-after":
            if let space = Self.vertical(Substring(value)) { marginBottom = space }
        case "padding-left", "padding-inline-start":
            if let inset = Self.horizontal(Substring(value)) { paddingLeft = inset }
        case "padding-right", "padding-inline-end":
            if let inset = Self.horizontal(Substring(value)) { paddingRight = inset }
        case "padding-top", "padding-block-start":
            if let space = Self.vertical(Substring(value)) { paddingTop = space }
        case "padding-bottom", "padding-block-end":
            if let space = Self.vertical(Substring(value)) { paddingBottom = space }
        case "display":
            if value == "none" {
                display = Display.none
            } else if value.hasPrefix("inline") || value == "contents" || value == "ruby" {
                display = .inline
            } else if value != "inherit", value != "initial", value != "unset" {
                display = .block
            }
        case "visibility":
            if value == "hidden" || value == "collapse" { hidden = true } else if value == "visible" { hidden = false }
        case "vertical-align":
            switch value {
            case "super": raised = 1
            case "sub": raised = -1
            case "baseline": raised = 0
            default: break
            }
        case "font-variant", "font-variant-caps":
            if value.split(separator: " ").contains(where: { $0 == "small-caps" || $0 == "all-small-caps" }) {
                smallCaps = true
            } else if value == "normal" || value == "none" {
                smallCaps = false
            }
        case "direction":
            if value == "rtl" { direction = .rtl } else if value == "ltr" { direction = .ltr }
        case "list-style", "list-style-type":
            marker = !value.split(separator: " ").contains("none")
        default:
            break
        }
    }

    /// `font: italic bold 12px/1.4 "Family", serif` — only the size and the family are taken.
    private mutating func setFont(_ value: String) {
        var rest = Substring(value)
        while !rest.isEmpty {
            rest = rest.drop(while: \.isWhitespace)
            let word = rest.prefix { !$0.isWhitespace }
            guard !word.isEmpty else { return }
            rest = rest[word.endIndex...]
            let sizePart = word.split(separator: "/", omittingEmptySubsequences: false).first ?? word
            guard let parsed = Self.fontSize(Substring(sizePart.lowercased()), bareNumbers: false) else { continue }
            size = parsed
            rest = rest.drop(while: \.isWhitespace)
            if rest.hasPrefix("/") {
                // A line height written apart from the size: "12px / 1.4 serif".
                rest = rest.dropFirst().drop(while: \.isWhitespace).drop { !$0.isWhitespace }
            }
            if let names = Self.families(String(rest)) { family = names }
            return
        }
    }

    // MARK: Values

    enum Length: Equatable {
        case em(Double)
        case percent(Double)
    }

    /// Splits "1.5em" into the number and the unit.
    static func number(_ text: Substring) -> (value: Double, unit: Substring)? {
        var index = text.startIndex
        if index < text.endIndex, text[index] == "-" || text[index] == "+" { index = text.index(after: index) }
        var digits = false
        while index < text.endIndex, let ascii = text[index].asciiValue, (ascii >= 48 && ascii <= 57) || ascii == 46 {
            if ascii != 46 { digits = true }
            index = text.index(after: index)
        }
        guard digits, let value = Double(text[..<index]) else { return nil }
        return (value, text[index...])
    }

    /// A length in ems of the reader's font, or a percentage. `text` is lowercased.
    static func length(_ text: Substring) -> Length? {
        guard let (value, unit) = number(text) else { return nil }
        switch unit {
        case "em", "rem": return .em(value)
        case "px", "": return .em(value / 16)
        case "pt": return .em(value / 12)
        case "pc": return .em(value)
        case "in": return .em(value * 6)
        case "cm": return .em(value * 2.36)
        case "mm": return .em(value * 0.236)
        case "q": return .em(value * 0.059)
        case "ex", "ch": return .em(value / 2)
        case "%", "vw": return .percent(value)
        default: return nil
        }
    }

    /// A side margin: ems plus a part of the column width.
    static func horizontal(_ text: Substring) -> Inset? {
        if text == "auto" { return Inset() }
        switch length(text) {
        case .em(let em): return Inset(em: em)
        case .percent(let percent): return Inset(part: percent / 100)
        case nil: return nil
        }
    }

    /// Space above or below in ems; a percentage counts as nothing.
    static func vertical(_ text: Substring) -> Double? {
        if text == "auto" { return 0 }
        switch length(text) {
        case .em(let em): return max(0, em)
        case .percent: return 0
        case nil: return nil
        }
    }

    private static func sides(_ value: String) -> (top: Double?, right: Inset?, bottom: Double?, left: Inset?) {
        let parts = value.split(whereSeparator: \.isWhitespace)
        guard !parts.isEmpty, parts.count <= 4 else { return (nil, nil, nil, nil) }
        let top = parts[0]
        let right = parts.count > 1 ? parts[1] : top
        let bottom = parts.count > 2 ? parts[2] : top
        let left = parts.count > 3 ? parts[3] : right
        return (vertical(top), horizontal(right), vertical(bottom), horizontal(left))
    }

    static func weight(_ value: String) -> Bool? {
        switch value {
        case "bold", "bolder": return true
        case "normal", "lighter": return false
        default:
            guard let (number, unit) = number(Substring(value)), unit.isEmpty else { return nil }
            return number >= 600
        }
    }

    private static let sizeNames: [Substring: Size] = [
        "xx-small": .absolute(0.6), "x-small": .absolute(0.75), "small": .absolute(0.89), "medium": .absolute(1),
        "large": .absolute(1.2), "x-large": .absolute(1.5), "xx-large": .absolute(2), "xxx-large": .absolute(3),
        "smaller": .relative(0.83), "larger": .relative(1.2),
    ]

    /// `bareNumbers` lets "12" stand for 12 px, as old books write it.
    static func fontSize(_ text: Substring, bareNumbers: Bool) -> Size? {
        if let named = sizeNames[text] { return named }
        guard let (value, unit) = number(text), value > 0 else { return nil }
        switch unit {
        case "em": return .relative(value)
        case "%": return .relative(value / 100)
        case "ex", "ch": return .relative(value / 2)
        case "": return bareNumbers ? .absolute(value / 16) : nil
        default:
            guard case .em(let em)? = length(text) else { return nil }
            return .absolute(em)
        }
    }

    private static let genericFamilies: Set<String> = ["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui"]

    /// Family names in the order the book wants them, without quotes; generic names in lower case.
    static func families(_ value: String) -> [String]? {
        let names = value.split(separator: ",").compactMap { part -> String? in
            let name = part.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            if name.isEmpty { return nil }
            let lower = name.lowercased()
            return genericFamilies.contains(lower) ? lower : name
        }
        if names.isEmpty { return nil }
        if names.count == 1, ["inherit", "initial", "unset"].contains(names[0].lowercased()) { return nil }
        return names
    }
}

/// A parsed stylesheet: the rules a reader can use, the fonts it declares and the sheets it imports.
struct StyleSheet: Sendable {
    /// What a selector is matched against. The path to an element is the list of these from the root down.
    struct Element: Sendable, Equatable {
        var tag: String
        var id: String?
        var classes: [String]

        init(_ tag: String, id: String? = nil, classes: [String] = []) {
            self.tag = tag
            self.id = id
            self.classes = classes
        }
    }

    /// A font declared with `@font-face`; `sources` are the file references as written, most wanted first.
    struct FontFace: Sendable, Equatable {
        var family: String
        var bold: Bool
        var italic: Bool
        var sources: [String]
    }

    struct Compound: Sendable, Equatable {
        var tag: String?
        var id: String?
        var classes: [String] = []

        func matches(_ element: Element) -> Bool {
            if let tag, tag != element.tag { return false }
            if let id, id != element.id { return false }
            for name in classes where !element.classes.contains(name) { return false }
            return true
        }
    }

    /// Simple selectors joined by descendant and child combinators.
    struct Selector: Sendable, Equatable {
        var parts: [Compound]
        /// `child[i]` is true when `parts[i]` must be the parent of `parts[i + 1]`, not just an ancestor.
        var child: [Bool]

        var specificity: Int {
            parts.reduce(0) { $0 + ($1.id == nil ? 0 : 10_000) + $1.classes.count * 100 + ($1.tag == nil ? 0 : 1) }
        }

        init?(_ text: String) { self.init(Substring(text)) }

        /// Returns nil for anything this engine does not match: pseudo-classes and elements, attributes,
        /// sibling combinators, escapes.
        init?(_ text: Substring) {
            enum Kind { case tag, name, id }
            var parts: [Compound] = []
            var child: [Bool] = []
            var current = Compound()
            var open = false
            var wantsChild = false
            var kind = Kind.tag
            var token = ""
            var valid = true

            func endToken() {
                if token.isEmpty {
                    if kind != .tag { valid = false }
                } else {
                    switch kind {
                    case .tag: current.tag = token.lowercased()
                    case .name: current.classes.append(token)
                    case .id: current.id = token
                    }
                    open = true
                    token = ""
                }
                kind = .tag
            }
            func endCompound() {
                guard open else { return }
                if !parts.isEmpty { child.append(wantsChild) }
                parts.append(current)
                current = Compound()
                open = false
                wantsChild = false
            }

            for scalar in text.unicodeScalars {
                switch scalar {
                case " ", "\t", "\n", "\r", "\u{0C}":
                    endToken(); endCompound()
                case ">":
                    endToken(); endCompound()
                    if parts.isEmpty || wantsChild { return nil }
                    wantsChild = true
                case ".":
                    endToken(); kind = .name
                case "#":
                    endToken(); kind = .id
                case "*":
                    endToken(); open = true
                case ":", "[", "]", "+", "~", "\\", "|", "(", ")", ",", "{", "}", "@", "\"", "'", "=":
                    return nil
                default:
                    token.unicodeScalars.append(scalar)
                }
                if !valid { return nil }
            }
            endToken(); endCompound()
            guard valid, !parts.isEmpty, !wantsChild else { return nil }
            self.parts = parts
            self.child = child
        }

        /// `path` runs from the root to the element in question.
        func matches(_ path: [Element]) -> Bool {
            guard let element = path.last, let subject = parts.last, subject.matches(element) else { return false }
            if parts.count == 1 { return true }
            // `failed[part * path.count + position]`: `part` is known not to match above `position`.
            var failed = [Bool](repeating: false, count: (parts.count - 1) * path.count)
            return matchesAncestors(part: parts.count - 2, below: path.count - 1, path, &failed)
        }

        /// Right to left. After a descendant link the nearest match is enough when nothing to the left needs an exact
        /// parent; otherwise every candidate is tried, and dead ends are remembered, so the cost stays polynomial.
        private func matchesAncestors(part: Int, below: Int, _ path: [Element], _ failed: inout [Bool]) -> Bool {
            if part < 0 { return true }
            if child[part] {
                return below >= 1 && parts[part].matches(path[below - 1])
                    && matchesAncestors(part: part - 1, below: below - 1, path, &failed)
            }
            let key = part * path.count + below
            if failed[key] { return false }
            let nearestIsEnough = part == 0 || !child[part - 1]
            var ancestor = below - 1
            while ancestor >= 0 {
                if parts[part].matches(path[ancestor]) {
                    if matchesAncestors(part: part - 1, below: ancestor, path, &failed) { return true }
                    if nearestIsEnough { break }
                }
                ancestor -= 1
            }
            failed[key] = true
            return false
        }
    }

    struct Entry: Sendable {
        var selector: Selector
        var specificity: Int
        /// Index of the rule in `rules`; also its place in source order.
        var rule: Int
    }

    private(set) var rules: [StyleDeclarations] = []
    private(set) var entries: [Entry] = []
    private(set) var fontFaces: [FontFace] = []
    /// References of `@import`ed sheets, as written.
    private(set) var imports: [String] = []

    // Entries are filed under the most telling part of their last compound, so an element looks at few of them.
    private var byID: [String: [Int]] = [:]
    private var byClass: [String: [Int]] = [:]
    private var byTag: [String: [Int]] = [:]
    private var universal: [Int] = []

    init() {}

    init(css: String) {
        var parser = Parser(bytes: Self.withoutComments(Array(css.utf8)))
        parser.parseRules(nested: false, enabled: true, into: &self)
    }

    init(data: Data) {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        self.init(css: String(data: bytes, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self))
    }

    /// One sheet with the rules of all of them, in order.
    init(merging sheets: [StyleSheet]) {
        for sheet in sheets {
            let offset = rules.count
            rules += sheet.rules
            fontFaces += sheet.fontFaces
            for entry in sheet.entries {
                file(Entry(selector: entry.selector, specificity: entry.specificity, rule: entry.rule + offset))
            }
        }
    }

    /// True when the sheet has nothing to say about how elements look.
    var isEmpty: Bool { entries.isEmpty }

    /// Rewrites the file references of the declared fonts, which are written relative to the sheet.
    mutating func resolveFontSources(_ resolve: (String) -> String) {
        for index in fontFaces.indices { fontFaces[index].sources = fontFaces[index].sources.map(resolve) }
    }

    private mutating func file(_ entry: Entry) {
        let index = entries.count
        entries.append(entry)
        guard let last = entry.selector.parts.last else { return }
        if let id = last.id {
            byID[id, default: []].append(index)
        } else if let name = last.classes.first {
            byClass[name, default: []].append(index)
        } else if let tag = last.tag {
            byTag[tag, default: []].append(index)
        } else {
            universal.append(index)
        }
    }

    fileprivate mutating func add(selectors: String, body: String) {
        let declarations = StyleDeclarations(css: body)
        guard !declarations.isEmpty else { return }
        var used = false
        for text in selectors.split(separator: ",") {
            guard let selector = Selector(text) else { continue }
            file(Entry(selector: selector, specificity: selector.specificity, rule: rules.count))
            used = true
        }
        if used { rules.append(declarations) }
    }

    fileprivate mutating func addFontFace(_ body: String) {
        var family = ""
        var bold = false
        var italic = false
        var sources: [String] = []
        for declaration in Self.split(body, at: 0x3B) {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let name = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = declaration[declaration.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "font-family":
                family = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            case "font-weight":
                let first = value.lowercased().split(separator: " ").first.map(String.init) ?? ""
                bold = StyleDeclarations.weight(first) ?? false
            case "font-style":
                let lower = value.lowercased()
                italic = lower.hasPrefix("italic") || lower.hasPrefix("oblique")
            case "src":
                sources += Self.urls(in: value)
            default:
                break
            }
        }
        if !family.isEmpty, !sources.isEmpty {
            fontFaces.append(FontFace(family: family, bold: bold, italic: italic, sources: sources))
        }
    }

    fileprivate mutating func addImport(_ prelude: String) {
        let text = prelude.trimmingCharacters(in: .whitespacesAndNewlines)
        var reference = ""
        var rest = Substring("")
        if let url = Self.urls(in: text, includingData: true).first, let close = text.firstIndex(of: ")") {
            reference = url
            rest = text[text.index(after: close)...]
        } else if let first = text.first, first == "\"" || first == "'",
                  let close = text.dropFirst().firstIndex(of: first) {
            reference = String(text[text.index(after: text.startIndex)..<close])
            rest = text[text.index(after: close)...]
        }
        guard !reference.isEmpty, !reference.hasPrefix("data:"), Self.mediaApplies(String(rest)) else { return }
        imports.append(reference)
    }

    // MARK: Matching

    /// Lays every matching rule of `sheets` over `declarations`, weakest first: by specificity, then by the
    /// order of the sheets and of the rules in them. `path` runs from the root to the element.
    static func cascade(_ path: [Element], in sheets: [StyleSheet], into declarations: inout StyleDeclarations) {
        guard let element = path.last else { return }
        var found: [(specificity: Int, sheet: Int, rule: Int)] = []
        for (number, sheet) in sheets.enumerated() where !sheet.entries.isEmpty {
            func check(_ list: [Int]?) {
                guard let list else { return }
                for index in list {
                    let entry = sheet.entries[index]
                    if entry.selector.matches(path) { found.append((entry.specificity, number, entry.rule)) }
                }
            }
            if let id = element.id { check(sheet.byID[id]) }
            for name in element.classes { check(sheet.byClass[name]) }
            check(sheet.byTag[element.tag])
            check(sheet.universal)
        }
        if found.count > 1 {
            found.sort { ($0.specificity, $0.sheet, $0.rule) < ($1.specificity, $1.sheet, $1.rule) }
        }
        for match in found { declarations.merge(sheets[match.sheet].rules[match.rule]) }
    }

    /// What the sheets say about the last element of `path`.
    static func declarations(for path: [Element], in sheets: [StyleSheet]) -> StyleDeclarations {
        var result = StyleDeclarations()
        cascade(path, in: sheets, into: &result)
        return result
    }

    /// True when rules inside `@media <query>` are meant for a screen. A query that names no medium applies;
    /// print, speech and the private media of other reading systems do not.
    static func mediaApplies(_ query: String) -> Bool {
        let alternatives = query.lowercased().split(separator: ",")
        if alternatives.isEmpty { return true }
        return alternatives.contains { alternative in
            var words = alternative.split(whereSeparator: \.isWhitespace)[...]
            guard !words.isEmpty else { return true }
            var negated = false
            if words.first == "not" { negated = true; words = words.dropFirst() }
            if words.first == "only" { words = words.dropFirst() }
            var applies = true
            if let medium = words.first, !medium.hasPrefix("(") { applies = medium == "screen" || medium == "all" }
            return applies != negated
        }
    }

    // MARK: Text helpers

    /// Every `url(...)` in a value, unquoted.
    static func urls(in value: String, includingData: Bool = false) -> [String] {
        var result: [String] = []
        var rest = Substring(value)
        while let open = rest.range(of: "url(", options: .caseInsensitive) {
            guard let close = rest[open.upperBound...].firstIndex(of: ")") else { break }
            let url = rest[open.upperBound..<close].trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            if !url.isEmpty, includingData || !url.lowercased().hasPrefix("data:") { result.append(url) }
            rest = rest[rest.index(after: close)...]
        }
        return result
    }

    /// Splits at a separator byte that is outside quotes and brackets.
    static func split(_ text: String, at separator: UInt8) -> [Substring] {
        var result: [Substring] = []
        let bytes = text.utf8
        var start = bytes.startIndex
        var index = start
        var quote: UInt8 = 0
        var depth = 0
        while index != bytes.endIndex {
            let byte = bytes[index]
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == 0x22 || byte == 0x27 {
                quote = byte
            } else if byte == 0x28 {
                depth += 1
            } else if byte == 0x29 {
                depth = max(0, depth - 1)
            } else if byte == separator, depth == 0 {
                result.append(text[start..<index])
                start = bytes.index(after: index)
            }
            index = bytes.index(after: index)
        }
        result.append(text[start...])
        return result
    }

    /// Drops `/* ... */` and the `<!--` `-->` wrappers old pages put around a style element.
    private static func withoutComments(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        let count = bytes.count
        var index = 0
        var quote: UInt8 = 0
        while index < count {
            let byte = bytes[index]
            if quote != 0 {
                if byte == quote || byte == 0x0A { quote = 0 }
                output.append(byte)
                index += 1
            } else if byte == 0x2F, index + 1 < count, bytes[index + 1] == 0x2A {
                index += 2
                while index + 1 < count, !(bytes[index] == 0x2A && bytes[index + 1] == 0x2F) { index += 1 }
                index += 2
                output.append(0x20)
            } else if byte == 0x3C, index + 3 < count, bytes[index + 1] == 0x21, bytes[index + 2] == 0x2D, bytes[index + 3] == 0x2D {
                index += 4
            } else if byte == 0x2D, index + 2 < count, bytes[index + 1] == 0x2D, bytes[index + 2] == 0x3E {
                index += 3
            } else {
                if byte == 0x22 || byte == 0x27 { quote = byte }
                output.append(byte)
                index += 1
            }
        }
        return output
    }

    /// Walks the text of a sheet rule by rule.
    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        private func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

        private mutating func skipSpace() {
            while index < bytes.count, bytes[index] == 0x20 || (bytes[index] >= 0x09 && bytes[index] <= 0x0D) { index += 1 }
        }

        /// Reads up to, and not past, the next `{`, `;` or `}` outside quotes.
        private mutating func readPrelude() -> Range<Int> {
            let start = index
            var quote: UInt8 = 0
            while index < bytes.count {
                let byte = bytes[index]
                if quote != 0 {
                    if byte == quote || byte == 0x0A { quote = 0 }
                } else if byte == 0x22 || byte == 0x27 {
                    quote = byte
                } else if byte == 0x7B || byte == 0x3B || byte == 0x7D {
                    break
                }
                index += 1
            }
            return start..<index
        }

        /// Reads the inside of a block whose `{` was just passed, and steps over its `}`.
        private mutating func readBody() -> Range<Int> {
            let start = index
            var quote: UInt8 = 0
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if quote != 0 {
                    if byte == quote || byte == 0x0A { quote = 0 }
                } else if byte == 0x22 || byte == 0x27 {
                    quote = byte
                } else if byte == 0x7B {
                    depth += 1
                } else if byte == 0x7D {
                    if depth == 0 { break }
                    depth -= 1
                }
                index += 1
            }
            let range = start..<index
            if index < bytes.count { index += 1 }
            return range
        }

        mutating func parseRules(nested: Bool, enabled: Bool, into sheet: inout StyleSheet) {
            while true {
                skipSpace()
                guard index < bytes.count else { return }
                let byte = bytes[index]
                if byte == 0x7D {
                    index += 1
                    if nested { return }
                    continue
                }
                if byte == 0x3B {
                    index += 1
                    continue
                }
                let prelude = text(readPrelude())
                guard index < bytes.count else { return }
                if bytes[index] != 0x7B {
                    // A statement without a block: only `@import` matters.
                    if bytes[index] == 0x3B { index += 1 }
                    if enabled, byte == 0x40, prelude.lowercased().hasPrefix("@import") {
                        sheet.addImport(String(prelude.dropFirst(7)))
                    }
                    continue
                }
                index += 1
                guard byte == 0x40 else {
                    let body = text(readBody())
                    if enabled { sheet.add(selectors: prelude, body: body) }
                    continue
                }
                let name = prelude.dropFirst().prefix { $0.isLetter || $0 == "-" }.lowercased()
                let query = String(prelude.dropFirst(name.count + 1))
                switch name {
                case "media":
                    parseRules(nested: true, enabled: enabled && StyleSheet.mediaApplies(query), into: &sheet)
                case "supports", "layer", "document", "-moz-document":
                    parseRules(nested: true, enabled: enabled, into: &sheet)
                case "font-face":
                    let body = text(readBody())
                    if enabled { sheet.addFontFace(body) }
                default:
                    _ = readBody()
                }
            }
        }
    }
}

/// Thread-safe memoized stylesheet and `@font-face` cache shared by EPUB, CHM, and KF8/MOBI readers.
final class StyleSheetCache<Key: Hashable & Sendable>: Sendable {
    private struct State {
        var plain: [Key: StyleSheet?] = [:]
        var complete: [Key: StyleSheet?] = [:]
        var fonts: [BookFont]?
    }

    private static var fontExtensions: [String] { ["ttf", "otf", "ttc", "woff", "woff2"] }

    private let state = Mutex(State())

    /// Returns a parsed stylesheet for `key` (optionally merging one level of `@import`s).
    func sheet(_ key: Key, dropEmpty: Bool = false, load: (Key) -> StyleSheet?,
               resolveImport: ((String) -> (key: Key, load: () -> StyleSheet?))? = nil) -> StyleSheet? {
        if let known = state.withLock({ $0.complete[key] }) { return known }
        let base = plainSheet(key, load: { load(key) })
        var result = base
        if let own = base, !own.imports.isEmpty, let resolveImport {
            let imported = own.imports.compactMap { reference -> StyleSheet? in
                let resolved = resolveImport(reference)
                return plainSheet(resolved.key, load: resolved.load)
            }
            if !imported.isEmpty {
                result = StyleSheet(merging: imported + [own])
            }
        }
        if dropEmpty, result?.isEmpty == true { result = nil }
        state.withLock { $0.complete[key] = .some(result) }
        return result
    }

    private func plainSheet(_ key: Key, load: () -> StyleSheet?) -> StyleSheet? {
        if let known = state.withLock({ $0.plain[key] }) { return known }
        let made = load()
        state.withLock { $0.plain[key] = .some(made) }
        return made
    }

    /// Collects unique `@font-face` declarations across `keys`, resolved once on first access.
    func fonts(for keys: [Key], sheet: (Key) -> StyleSheet?, pickSource: ([String]) -> String?) -> [BookFont] {
        if let known = state.withLock({ $0.fonts }) { return known }
        var collected: [BookFont] = []
        for key in keys {
            guard let parsed = sheet(key) else { continue }
            for face in parsed.fontFaces {
                guard let path = pickSource(face.sources) else { continue }
                let font = BookFont(family: face.family, bold: face.bold, italic: face.italic, path: path)
                if !collected.contains(font) { collected.append(font) }
            }
        }
        state.withLock { $0.fonts = collected }
        return collected
    }

    /// Picks the archive font source in the easiest format to load (`ttf`, `otf`, `ttc`, `woff`, `woff2`).
    static func preferredFontSource(_ sources: [String], exists: (String) -> Bool) -> String? {
        let usable = sources.compactMap { path -> (rank: Int, path: String)? in
            guard let rank = fontExtensions.firstIndex(of: (path as NSString).pathExtension.lowercased()),
                  exists(path) else { return nil }
            return (rank, path)
        }
        return usable.min(by: { $0.rank < $1.rank })?.path
    }
}
