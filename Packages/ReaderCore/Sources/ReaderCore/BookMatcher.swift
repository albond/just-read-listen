import Foundation

/// Decides whether two files are the same book.
public enum BookMatcher {
    private static let volumePatterns: [NSRegularExpression] = [
        #"[\(\[\{][^\)\]\}]*[\)\]\}]\s*$"#,
        #"[\s,._-]+(vol(ume)?|book|part|ch(apters?)?|том|книга|часть|частина|главы?|розділи?)\.?\s*\d+(\s*[-–—]\s*\d+)?\s*$"#,
        #"[\s,._-]+\d+\s*[-–—]\s*\d+\s*$"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// A normalised "title|author" key: case, punctuation, volume marks and spacing are ignored.
    public static func key(title: String, author: String) -> String {
        normalise(stripVolume(title)) + "|" + normalise(author)
    }

    /// Removes trailing range or volume marks: "Title 1-500", "Title (vol. 2)", "Title [ch. 501-900]".
    public static func stripVolume(_ title: String) -> String {
        var text = title
        var changed = true
        while changed {
            changed = false
            for regex in volumePatterns {
                let full = NSRange(text.startIndex..<text.endIndex, in: text)
                if let match = regex.firstMatch(in: text, range: full),
                   let range = Range(match.range, in: text),
                   range.lowerBound > text.startIndex {
                    text.removeSubrange(range)
                    changed = true
                }
            }
        }
        return text
    }

    static func normalise(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let scalars = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }
}
