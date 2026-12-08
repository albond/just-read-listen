import Foundation

/// Python's `urllib.parse.urlencode(query)` and `quote_plus`, which differ from `URLComponents`: a space is
/// `+`, only letters, digits and `_.-~` stay as they are, and values are `str(value)` first (so `True`, not
/// `true`).
public enum PyURLEncode {
    public enum Value: Sendable, Hashable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
        case string(String)
        case int(Int)
        case bool(Bool)
        case float(Double)

        public init(stringLiteral value: String) { self = .string(value) }
        public init(integerLiteral value: Int) { self = .int(value) }
        public init(booleanLiteral value: Bool) { self = .bool(value) }

        /// `str(value)`.
        public var text: String {
            switch self {
            case .string(let s): s
            case .int(let i): String(i)
            case .bool(let b): b ? "True" : "False"
            case .float(let d): PyString.repr(d)
            }
        }
    }

    /// `urlencode(list_or_dict)` in the given order.
    public static func urlencode(_ pairs: [(String, Value)]) -> String {
        pairs.map { quotePlus($0.0) + "=" + quotePlus($0.1.text) }.joined(separator: "&")
    }

    /// `quote_plus(text, safe="")`.
    public static func quotePlus(_ text: String, safe: String = "") -> String {
        encode(text, safe: safe, spaceAsPlus: true)
    }

    /// `quote(text, safe="/")`: as `quote_plus` but a space is `%20` and `/` stays.
    public static func quote(_ text: String, safe: String = "/") -> String {
        encode(text, safe: safe, spaceAsPlus: false)
    }

    private static func encode(_ text: String, safe: String, spaceAsPlus: Bool) -> String {
        let safeBytes = Set(safe.utf8)
        var out = ""
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: " ") where spaceAsPlus:
                out += "+"
            default:
                if safeBytes.contains(byte) {
                    out.unicodeScalars.append(Unicode.Scalar(byte))
                } else {
                    out += String(format: "%%%02X", byte)
                }
            }
        }
        return out
    }
}
