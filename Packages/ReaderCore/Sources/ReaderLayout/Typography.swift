import CoreText
import Foundation

/// Whether the lines of a hard-wrapped file are set as the paragraphs they were cut from.
public enum JoinLines: String, Hashable, Sendable, Codable, CaseIterable {
    /// Lines cut at the file's own width are joined unless the end of a line shows a paragraph ends there; shorter
    /// lines too when "Remove blank lines and extra spaces" is on.
    case automatic
    /// Every line the file runs on into the next is joined to it.
    case always
    /// Every line stands as the file has it.
    case never
}

/// Everything that decides how the text of a book is set. Two equal values always give the same lines, so
/// views key their layout on it.
public struct Typography: Hashable, @unchecked Sendable {
    public var font: ReaderFont = .newYork
    /// Reading size in points; every other size is a multiple of it.
    public var size: CGFloat = 19
    /// Line height as a multiple of the size.
    public var lineHeight: CGFloat = 1.6
    public var justify = false
    public var hyphenate = true
    /// Indent the first line of a paragraph.
    public var indent = true
    public var bookFonts = false
    public var bookStyles = true
    /// Remove blank lines and extra spaces.
    public var trim = false
    /// Join the lines of a hard-wrapped file into paragraphs, and close the gaps such wraps leave in unspaced scripts.
    public var joinLines: JoinLines = .automatic
    /// Language of the book as a BCP-47 tag, when the book names it.
    public var language: String?
    public var ink: CGColor

    public init(font: ReaderFont = .newYork, size: CGFloat = 19, lineHeight: CGFloat = 1.6, justify: Bool = false, hyphenate: Bool = true,
                indent: Bool = true, bookFonts: Bool = false, bookStyles: Bool = true, trim: Bool = false, joinLines: JoinLines = .automatic,
                language: String? = nil, ink: CGColor = CGColor(gray: 0, alpha: 1)) {
        self.font = font
        self.size = size
        self.lineHeight = lineHeight
        self.justify = justify
        self.hyphenate = hyphenate
        self.indent = indent
        self.bookFonts = bookFonts
        self.bookStyles = bookStyles
        self.trim = trim
        self.joinLines = joinLines
        self.language = language
        self.ink = ink
    }

    /// Sizes that follow from the settings, worked out once per layout.
    public struct Metrics: @unchecked Sendable {
        public let body: CTFont
        public let ascent: CGFloat
        public let descent: CGFloat
        /// Height the body font asks for by itself: ascent, descent and leading.
        public let natural: CGFloat
        /// Space added below every line to reach the chosen line height.
        public let extra: CGFloat
        /// From one body baseline to the next.
        public let line: CGFloat
        /// Ordinary space between two paragraphs: 0.7 of a body line. A book margin of 1 em is this much.
        public let gap: CGFloat
        /// First-line indent.
        public let indent: CGFloat
        /// Width of a space in the body font.
        public let space: CGFloat
    }

    public var metrics: Metrics {
        let body = font.font(size: size)
        let natural = CTFontGetAscent(body) + CTFontGetDescent(body) + CTFontGetLeading(body)
        let extra = max(0, size * lineHeight - natural)
        var space = size * 0.25
        var character: UniChar = 0x20
        var glyph = CGGlyph()
        if CTFontGetGlyphsForCharacters(body, &character, &glyph, 1) {
            space = CGFloat(CTFontGetAdvancesForGlyphs(body, .horizontal, &glyph, nil, 1))
        }
        return Metrics(body: body, ascent: CTFontGetAscent(body), descent: CTFontGetDescent(body), natural: natural, extra: extra, line: natural + extra, gap: (natural + extra) * 0.7, indent: size * 1.4, space: space)
    }

    /// Size of a heading of a level from 1 to 6.
    public func headingSize(level: Int) -> CGFloat { size * Self.headingScale(level: level) }

    /// A heading's size against the reader's size.
    public static func headingScale(level: Int) -> CGFloat { [1.6, 1.4, 1.2, 1.05, 1, 1][min(max(level, 1), 6) - 1] }
}
