import Foundation

/// Python `str` behaviour for the ported code. Python counts, slices and searches by Unicode code points and
/// compares them exactly, without canonical equivalence; Swift's `String` does neither, so the ports work on
/// arrays of scalars and use these helpers wherever the Python used a `str` method.
public enum PyString {
    public typealias Scalars = [Unicode.Scalar]

    public static func scalars(_ text: String) -> Scalars { Array(text.unicodeScalars) }

    public static func string(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// `len(text)`.
    public static func len(_ text: String) -> Int { text.unicodeScalars.count }

    /// `str.isspace()` for one character: bidirectional class WS, B or S, or category Zs. This is wider than
    /// ICU's `\s` and `CharacterSet.whitespacesAndNewlines` (it has U+001C to U+001F and U+0085).
    public static func isSpace(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            true
        default:
            false
        }
    }

    /// The same set as a regular expression class, for patterns that used Python's `\s`.
    public static let spaceClass = #"[\t-\r\x{1C}-\x{20}\x{85}\x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}]"#

    /// Python's `\w` in a `str` pattern: letters, numbers and the underscore.
    public static let wordClass = #"[\p{L}\p{N}_]"#

    /// `str.isdigit()` for one character: numeric type Digit or Decimal.
    public static func isDigit(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.numericType {
        case .decimal?, .digit?: true
        default: false
        }
    }

    /// `str.isalpha()` for one character: categories Lu, Ll, Lt, Lm, Lo.
    public static func isAlpha(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    /// `unicodedata.category(c).startswith("P")`.
    public static func isPunctuationCategory(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation: true
        default: false
        }
    }

    /// `str.strip()` with no argument.
    public static func strip(_ s: ArraySlice<Unicode.Scalar>) -> ArraySlice<Unicode.Scalar> {
        var lower = s.startIndex
        var upper = s.endIndex
        while lower < upper, isSpace(s[lower]) { lower += 1 }
        while upper > lower, isSpace(s[upper - 1]) { upper -= 1 }
        return s[lower..<upper]
    }

    public static func strip(_ s: Scalars) -> Scalars { Array(strip(s[...])) }

    public static func strip(_ s: String) -> String { string(strip(scalars(s)[...])) }

    /// `str.lstrip()` with no argument.
    public static func lstrip(_ s: Scalars) -> Scalars {
        var lower = 0
        while lower < s.count, isSpace(s[lower]) { lower += 1 }
        return Array(s[lower...])
    }

    /// `str.find(sub, start)`: the first index at or after `start`, or -1. An empty `sub` is found at `start`.
    public static func find(_ s: Scalars, _ sub: Scalars, from start: Int = 0) -> Int {
        let begin = start < 0 ? max(0, s.count + start) : start
        if sub.isEmpty { return begin <= s.count ? begin : -1 }
        guard s.count >= sub.count, begin <= s.count - sub.count else { return -1 }
        var i = begin
        while i <= s.count - sub.count {
            if s[i] == sub[0] {
                var j = 1
                while j < sub.count, s[i + j] == sub[j] { j += 1 }
                if j == sub.count { return i }
            }
            i += 1
        }
        return -1
    }

    /// `str.rfind(sub)`.
    public static func rfind(_ s: Scalars, _ sub: Scalars) -> Int {
        if sub.isEmpty { return s.count }
        guard s.count >= sub.count else { return -1 }
        var i = s.count - sub.count
        while i >= 0 {
            if s[i..<(i + sub.count)].elementsEqual(sub) { return i }
            i -= 1
        }
        return -1
    }

    /// `sub in s`.
    public static func contains(_ s: Scalars, _ sub: Scalars) -> Bool { find(s, sub) >= 0 }

    /// `str.replace(old, new)`: every non-overlapping occurrence, left to right.
    public static func replace(_ s: Scalars, _ old: Scalars, _ new: Scalars) -> Scalars {
        guard !old.isEmpty else { return s }
        var result: Scalars = []
        result.reserveCapacity(s.count)
        var i = 0
        while true {
            let found = find(s, old, from: i)
            if found < 0 { break }
            result.append(contentsOf: s[i..<found])
            result.append(contentsOf: new)
            i = found + old.count
        }
        result.append(contentsOf: s[i...])
        return result
    }

    public static func replace(_ s: String, _ old: String, _ new: String) -> String {
        string(replace(scalars(s), scalars(old), scalars(new)))
    }

    /// `str.split(sep)` with an explicit separator: keeps empty pieces.
    public static func split(_ s: Scalars, _ sep: Scalars) -> [Scalars] {
        precondition(!sep.isEmpty, "empty separator")
        var pieces: [Scalars] = []
        var i = 0
        while true {
            let found = find(s, sep, from: i)
            if found < 0 { break }
            pieces.append(Array(s[i..<found]))
            i = found + sep.count
        }
        pieces.append(Array(s[i...]))
        return pieces
    }

    /// `text[start:end]` with Python's clamping of out-of-range bounds.
    public static func slice(_ s: Scalars, _ start: Int, _ end: Int? = nil) -> Scalars {
        func clamp(_ value: Int) -> Int {
            let v = value < 0 ? s.count + value : value
            return min(max(v, 0), s.count)
        }
        let lower = clamp(start)
        let upper = clamp(end ?? s.count)
        return lower < upper ? Array(s[lower..<upper]) : []
    }

    /// `str.lower()`: the full Unicode lowercase mapping, as Python uses it.
    public static func lower(_ s: String) -> String { s.lowercased() }

    /// A dictionary key that compares code points exactly, as a Python `dict[str, ...]` does.
    public struct Key: Hashable, Sendable {
        public let values: [UInt32]
        public init(_ text: String) { values = text.unicodeScalars.map(\.value) }
        public init(_ scalars: some Sequence<Unicode.Scalar>) { values = scalars.map(\.value) }
    }

    /// `repr(text)` for a `str`: single quotes unless the text has a single quote and no double quote.
    public static func repr(_ text: String) -> String {
        let hasSingle = text.unicodeScalars.contains("'")
        let hasDouble = text.unicodeScalars.contains("\"")
        let quote: Unicode.Scalar = hasSingle && !hasDouble ? "\"" : "'"
        var out = String(quote)
        for c in text.unicodeScalars {
            switch c {
            case quote, "\\": out += "\\" + String(c)
            case "\t": out += "\\t"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default:
                if c.value < 0x20 || c.value == 0x7F {
                    out += String(format: "\\x%02x", c.value)
                } else if c.value < 0x7F || isPrintable(c) {
                    out.unicodeScalars.append(c)
                } else if c.value <= 0xFF {
                    out += String(format: "\\x%02x", c.value)
                } else if c.value <= 0xFFFF {
                    out += String(format: "\\u%04x", c.value)
                } else {
                    out += String(format: "\\U%08x", c.value)
                }
            }
        }
        out.unicodeScalars.append(quote)
        return out
    }

    /// `str.isprintable()` for one character outside ASCII.
    static func isPrintable(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: false
        case .spaceSeparator: c == " "
        default: true
        }
    }

    /// `repr(list_of_str)`, as an f-string prints a list.
    public static func repr(_ list: [String]) -> String {
        "[" + list.map { repr($0) }.joined(separator: ", ") + "]"
    }

    /// `repr(float)` / `str(float)`: the shortest digits that read back the same, in fixed notation when the
    /// decimal exponent is from -4 to 15 and in exponent notation (at least two exponent digits) otherwise.
    public static func repr(_ value: Double) -> String {
        if value.isNaN { return "nan" }
        if value.isInfinite { return value < 0 ? "-inf" : "inf" }
        if value == 0 { return value.sign == .minus ? "-0.0" : "0.0" }
        let (negative, digits, exponent) = shortestDigits(value)
        // `exponent` is the power of ten of the first digit.
        var body: String
        if exponent >= -4 && exponent < 16 {
            if exponent >= digits.count - 1 {
                body = digits + String(repeating: "0", count: exponent - digits.count + 1) + ".0"
            } else if exponent >= 0 {
                let split = digits.index(digits.startIndex, offsetBy: exponent + 1)
                body = String(digits[..<split]) + "." + String(digits[split...])
            } else {
                body = "0." + String(repeating: "0", count: -exponent - 1) + digits
            }
        } else {
            let mantissa = digits.count == 1 ? digits : String(digits.prefix(1)) + "." + String(digits.dropFirst())
            let sign = exponent < 0 ? "-" : "+"
            let magnitude = abs(exponent)
            body = mantissa + "e" + sign + (magnitude < 10 ? "0" : "") + String(magnitude)
        }
        return (negative ? "-" : "") + body
    }

    /// The shortest round-trip digits of a finite, non-zero value, read from Swift's own shortest form.
    private static func shortestDigits(_ value: Double) -> (Bool, String, Int) {
        var text = "\(value.magnitude)"
        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exponent = Int(text[text.index(after: e)...]) ?? 0
            text = String(text[..<e])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let integer = String(parts[0])
        let fraction = parts.count > 1 ? String(parts[1]) : ""
        var digits = integer + fraction
        var pointExponent = integer.count - 1 + exponent
        while digits.hasPrefix("0") && digits.count > 1 {
            digits.removeFirst()
            pointExponent -= 1
        }
        while digits.hasSuffix("0") && digits.count > 1 { digits.removeLast() }
        return (value.sign == .minus, digits, pointExponent)
    }
}
