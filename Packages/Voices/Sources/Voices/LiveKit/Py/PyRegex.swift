import Foundation

/// Python `re` behaviour over `NSRegularExpression` for the ported code.
///
/// Differences that matter and how they are handled:
/// - Python reports positions in code points; ICU in UTF-16 units. Every position here is a code point index.
/// - Python's `\s` and `\w` in `str` patterns are wider or different from ICU's; patterns use
///   `PyString.spaceClass` and `PyString.wordClass` in their place.
/// - Replacement templates (`"\\1<prd>"`) are written as closures, so ICU's `$` template syntax never applies.
/// - `re.sub` replaces non-overlapping matches from left to right, as `NSRegularExpression` finds them.
public struct PyRegex: @unchecked Sendable {
    // NSRegularExpression is immutable and documented as safe to use from several threads.
    public let regex: NSRegularExpression

    public init(_ pattern: String) {
        do {
            regex = try NSRegularExpression(pattern: pattern)
        } catch {
            preconditionFailure("bad pattern \(pattern): \(error)")
        }
    }

    public struct Match: Sendable {
        /// The whole match and each group: the text, or nil when the group did not take part.
        public let groups: [String?]
        /// Code point positions of the whole match.
        public let start: Int
        public let end: Int

        /// `m.group(n)`, with "" for a group that did not take part, as a `\\n` template gives.
        public func group(_ index: Int) -> String { groups[index] ?? "" }
    }

    /// `re.finditer(pattern, text)`.
    public func finditer(_ text: String) -> [Match] {
        let ns = text as NSString
        let results = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !results.isEmpty else { return [] }
        let utf16 = Array(text.utf16)
        let map = Self.scalarIndexMap(utf16)
        return results.map { result in
            var groups: [String?] = []
            for i in 0..<result.numberOfRanges {
                let r = result.range(at: i)
                groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
            }
            return Match(groups: groups, start: map[result.range.location], end: map[NSMaxRange(result.range)])
        }
    }

    /// `re.sub(pattern, repl, text)` with `repl` as a function of the match.
    public func sub(_ text: String, _ replacement: (Match) -> String) -> String {
        let ns = text as NSString
        let results = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !results.isEmpty else { return text }
        let utf16 = Array(text.utf16)
        let map = Self.scalarIndexMap(utf16)
        var out = ""
        var last = 0
        for result in results {
            let range = result.range
            out += ns.substring(with: NSRange(location: last, length: range.location - last))
            var groups: [String?] = []
            for i in 0..<result.numberOfRanges {
                let r = result.range(at: i)
                groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
            }
            out += replacement(Match(groups: groups, start: map[range.location], end: map[NSMaxRange(range)]))
            last = NSMaxRange(range)
        }
        out += ns.substring(from: last)
        return out
    }

    /// `re.sub(pattern, template, text)` where the template only refers to groups as `\\1`, `\\2`.
    /// Pass the template already split: literal text and group numbers.
    public func sub(_ text: String, template: [TemplatePart]) -> String {
        sub(text) { match in
            template.map { part in
                switch part {
                case .text(let s): s
                case .group(let n): match.group(n)
                }
            }.joined()
        }
    }

    public enum TemplatePart: Sendable {
        case text(String)
        case group(Int)
    }

    /// `pattern.match(text)` for a single character: true when the pattern matches at the start.
    public func matchesStart(_ text: String) -> Bool {
        let ns = text as NSString
        return regex.firstMatch(in: text, options: [.anchored], range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// For each UTF-16 offset that starts a scalar (and the end), the code point index there.
    static func scalarIndexMap(_ utf16: [UInt16]) -> [Int] {
        var map = [Int](repeating: 0, count: utf16.count + 1)
        var scalar = 0
        var i = 0
        while i < utf16.count {
            map[i] = scalar
            if UTF16.isLeadSurrogate(utf16[i]), i + 1 < utf16.count, UTF16.isTrailSurrogate(utf16[i + 1]) {
                map[i + 1] = scalar
                i += 2
            } else {
                i += 1
            }
            scalar += 1
        }
        map[utf16.count] = scalar
        return map
    }
}
