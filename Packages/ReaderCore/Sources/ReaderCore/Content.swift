import CoreGraphics
import Foundation

// MARK: Inline

/// Where a link in the text goes.
public enum Link: Hashable, Sendable, Codable {
    /// A web or mail address: opened only after a tap and the system's confirmation.
    case external(String)
    /// A place inside the book: a file of the book and an anchor in it, found by `BookContent.locate(_:)`.
    case inside(path: String, fragment: String?)
    /// A note: its body comes from `BookContent.note(_:)` and is shown over the text.
    case note(id: String)

    /// The reference `BookContent.locate(_:)` takes for an inside link: "path#fragment", "#fragment" or "path".
    public var reference: String? {
        switch self {
        case .inside(let path, let fragment): fragment.map { "\(path)#\($0)" } ?? path
        case .note(let id): id
        case .external: nil
        }
    }
}

/// What a run of text is, when it is not simply the book's words. The words stay in the text, so no place moves; the
/// renderer and the voice decide what to do with them.
public enum RunRole: UInt8, Hashable, Sendable, Codable {
    /// A list bullet, number or task box already in the text: hung at the start side, skipped by the voice.
    case marker
    /// A raised note number: skipped by the voice, a tap opens the note (its target is the run's `link`).
    case noteRef
    /// The " | " a parser put between two cells of a table row: not drawn, it marks a cell boundary.
    case cellBreak
    /// Words the parser made up ("Notes", "Section 3"): drawn as they are.
    case generated
    /// The line break of a hard-wrapped line of page text: joined in the set text, skipped by the voice.
    case wrap
    /// The hyphen before such a break: not drawn, and the voice and search join the word.
    case wrapHyphen
    /// Text that is kept for places but neither drawn nor spoken: running heads, a lone hard-break mark, the alt
    /// text of a picture the book does not have.
    case hidden
}

/// A run of text with inline emphasis. `bold` and `italic` are always shown; the other styling is applied per the reader's settings.
/// Only `text` is in `Block.plainText`.
public struct TextRun: Hashable, Sendable, Codable {
    public var text: String
    public var bold: Bool
    public var italic: Bool
    public var underline: Bool
    /// Size relative to the text around the block: 1 is the reader's own size.
    public var scale: Double
    /// Font families the book asks for, most wanted first; generic names are "serif", "sans-serif", "monospace".
    public var family: [String]
    /// 1 for superscript, -1 for subscript.
    public var raised: Int
    /// Struck through: deleted text, as the book marks it.
    public var strike: Bool = false
    public var smallCaps: Bool = false
    /// Inline code: drawn on a background of its own, never hyphenated.
    public var code: Bool = false
    public var role: RunRole? = nil
    /// The direction the file gives the run (`dir`, `w:rtl`, `\rtlch`), only where it says so.
    public var direction: TextDirection? = nil
    /// The fields most runs never have, kept apart so a run stays small.
    private var extras: RunExtras? = nil

    public init(_ text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false,
                scale: Double = 1, family: [String] = [], raised: Int = 0) {
        self.text = text
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.scale = scale
        self.family = family
        self.raised = raised
    }

    /// Where the run links to.
    public var link: Link? {
        get { extras?.link }
        set { change { $0.link = newValue } }
    }

    /// The run's language (BCP 47), only where it differs from its block's.
    public var language: String? {
        get { extras?.language }
        set { change { $0.language = newValue } }
    }

    /// An annotation set above the run (HTML `<rt>`); not in the text.
    public var ruby: String? {
        get { extras?.ruby }
        set { change { $0.ruby = newValue } }
    }

    /// An id that points at the start of the run, for links into the middle of a paragraph.
    public var anchor: String? {
        get { extras?.anchor }
        set { change { $0.anchor = newValue } }
    }

    private mutating func change(_ edit: (inout RunExtras.Fields) -> Void) {
        var fields = extras?.fields ?? RunExtras.Fields()
        edit(&fields)
        extras = fields.isEmpty ? nil : RunExtras(fields)
    }

    /// True when two runs look the same and mean the same, so their text can be joined.
    public func sameStyle(as other: TextRun) -> Bool {
        bold == other.bold && italic == other.italic && underline == other.underline && scale == other.scale
            && family == other.family && raised == other.raised && strike == other.strike && smallCaps == other.smallCaps
            && code == other.code && role == other.role && direction == other.direction && extras == other.extras
    }

    /// True when the run has no structure beyond the emphasis and styling runs always had.
    public var isPlainStructure: Bool {
        !strike && !smallCaps && !code && role == nil && direction == nil && extras == nil
    }
}

/// The rare fields of a run, shared between copies of it.
final class RunExtras: Hashable, Sendable, Codable {
    struct Fields: Hashable, Sendable, Codable {
        var link: Link?
        var language: String?
        var ruby: String?
        var anchor: String?

        var isEmpty: Bool { link == nil && language == nil && ruby == nil && anchor == nil }
    }

    let fields: Fields

    init(_ fields: Fields) { self.fields = fields }

    var link: Link? { fields.link }
    var language: String? { fields.language }
    var ruby: String? { fields.ruby }
    var anchor: String? { fields.anchor }

    static func == (lhs: RunExtras, rhs: RunExtras) -> Bool { lhs === rhs || lhs.fields == rhs.fields }
    func hash(into hasher: inout Hasher) { hasher.combine(fields) }
    init(from decoder: any Decoder) throws { fields = try Fields(from: decoder) }
    func encode(to encoder: any Encoder) throws { try fields.encode(to: encoder) }
}

public extension Array where Element == TextRun {
    /// The text of the runs, joined.
    var plainText: String { count == 1 ? self[0].text : map(\.text).joined() }
}

/// Alignment as the book asks for it. `left` and `right` are physical sides; `start` and `end` follow the
/// paragraph's direction.
public enum TextAlign: String, Hashable, Sendable, Codable {
    case left, center, right, justify, start, end
}

/// A horizontal distance the book asks for: so many ems of the reader's font plus a part of the column width.
public struct Inset: Hashable, Sendable, Codable {
    public var em: Double
    public var part: Double

    public init(em: Double = 0, part: Double = 0) {
        self.em = em
        self.part = part
    }

    public var isZero: Bool { em == 0 && part == 0 }
}

// MARK: Structure

/// What a block is, when it is more than running text. Drawn whether or not "Use the book's styles" is on: it is
/// structure, not the book's dress.
public enum BlockRole: Hashable, Sendable, Codable {
    /// A quotation (`blockquote`, an FB2 epigraph or cite, a Word "Quote" paragraph), nested `depth` deep from 1.
    case quote(depth: Int)
    /// A line of a code block; consecutive lines with the same group form one box.
    case code(group: Int, language: String?)
    /// The caption of a picture or a table.
    case caption
    /// The body of a note, under the note's id.
    case noteBody(id: String)
    case titlePage
    /// A signature or an attribution under a quotation (FB2 `text-author`).
    case signature
}

/// The place of a block in a table. Two shapes reach the model: each cell its own block (HTML, Markdown), or a whole
/// row in one paragraph whose cells are split at `.cellBreak` runs (FB2, Word, OpenDocument, RTF), with `column` -1.
public struct TableCell: Hashable, Sendable, Codable {
    /// Which table of the chapter, from 0.
    public var table: Int
    public var row: Int
    /// -1 for a whole row in one paragraph.
    public var column: Int
    public var rowSpan: Int
    public var columnSpan: Int
    public var header: Bool
    public var align: TextAlign?

    public init(table: Int, row: Int, column: Int, rowSpan: Int = 1, columnSpan: Int = 1, header: Bool = false, align: TextAlign? = nil) {
        self.table = table
        self.row = row
        self.column = column
        self.rowSpan = rowSpan
        self.columnSpan = columnSpan
        self.header = header
        self.align = align
    }
}

/// How the book itself wants a block set. Parsers record only what the file says; `nil` and zero mean the
/// book says nothing and the reader's own setting stands. Nothing here is applied unless the reader keeps
/// "Use the book's styles" on, so switching it never changes the blocks or their order; the structure (`role`,
/// `table`, `direction`, `language`) is always applied.
public struct BlockStyle: Hashable, Sendable, Codable {
    public var align: TextAlign?
    /// First-line indent in ems; may be negative.
    public var indent: Double?
    public var left: Inset
    public var right: Inset
    /// Space above and below in ems; nil is the reader's ordinary gap between paragraphs.
    public var top: Double?
    public var bottom: Double?
    /// Size of the whole block relative to the reader's size.
    public var scale: Double
    public var family: [String]
    /// The block was one physical line of a plain text file: its line break may be a soft wrap, and
    /// "Remove blank lines and extra spaces" may join it with the next line.
    public var hardLine: Bool
    /// 0 for ordinary text; 1 and up for an item of a list, by depth. This is structure, not styling: a list
    /// item hangs off its marker and is never given a first-line indent, whatever the switches say.
    public var listLevel: Int
    /// The block goes on from the one before it after a forced line break: no gap above it and no first-line
    /// indent, whatever the switches say.
    public var continues: Bool
    /// A line of verse: never given a first-line indent, whatever the switches say.
    public var verse: Bool
    /// The direction the file gives the block; nil is the book's, then the first strong character's.
    public var direction: TextDirection? = nil
    /// The sentence goes on in the next chapter (a page break of a page book).
    public var flowsOn: Bool = false
    /// The fields most blocks never have, kept apart so a block stays small.
    private var extras: BlockExtras? = nil

    public init(align: TextAlign? = nil, indent: Double? = nil, left: Inset = Inset(), right: Inset = Inset(),
                top: Double? = nil, bottom: Double? = nil, scale: Double = 1, family: [String] = [], hardLine: Bool = false, listLevel: Int = 0,
                continues: Bool = false, verse: Bool = false) {
        self.align = align
        self.indent = indent
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
        self.scale = scale
        self.family = family
        self.hardLine = hardLine
        self.listLevel = listLevel
        self.continues = continues
        self.verse = verse
    }

    public static let plain = BlockStyle()

    /// The block's language (BCP 47), where the file names one.
    public var language: String? {
        get { extras?.fields.language }
        set { change { $0.language = newValue } }
    }

    public var role: BlockRole? {
        get { extras?.fields.role }
        set { change { $0.role = newValue } }
    }

    public var table: TableCell? {
        get { extras?.fields.table }
        set { change { $0.table = newValue } }
    }

    /// Ids that point at the start of the block.
    public var anchors: [String] {
        get { extras?.fields.anchors ?? [] }
        set { change { $0.anchors = newValue } }
    }

    private mutating func change(_ edit: (inout BlockExtras.Fields) -> Void) {
        var fields = extras?.fields ?? BlockExtras.Fields()
        edit(&fields)
        extras = fields.isEmpty ? nil : BlockExtras(fields)
    }
}

/// The rare fields of a block style, shared between copies of it.
final class BlockExtras: Hashable, Sendable, Codable {
    struct Fields: Hashable, Sendable, Codable {
        var language: String?
        var role: BlockRole?
        var table: TableCell?
        var anchors: [String] = []

        var isEmpty: Bool { language == nil && role == nil && table == nil && anchors.isEmpty }
    }

    let fields: Fields

    init(_ fields: Fields) { self.fields = fields }

    static func == (lhs: BlockExtras, rhs: BlockExtras) -> Bool { lhs === rhs || lhs.fields == rhs.fields }
    func hash(into hasher: inout Hasher) { hasher.combine(fields) }
    init(from decoder: any Decoder) throws { fields = try Fields(from: decoder) }
    func encode(to encoder: any Encoder) throws { try fields.encode(to: encoder) }
}

/// A picture of the book, as the file describes it.
public struct Picture: Hashable, Sendable, Codable {
    /// The picture's place inside the book, for `BookContent.resource(at:)`.
    public var path: String
    /// What the book says the picture shows; not in the text, spoken only on request.
    public var alt: String
    /// The size the file states (width and height attributes or CSS), in CSS pixels; nil when it says none.
    public var size: CGSize?
    /// The picture sat inside a line of text.
    public var inline: Bool
    public enum Tone: UInt8, Hashable, Sendable, Codable {
        case unknown
        case photo
        /// One colour on a transparent ground (a drawn letter, an ornament): drawn in the ink colour.
        case lineArt
    }
    public var tone: Tone
    public enum Role: UInt8, Hashable, Sendable, Codable { case body, cover, titlePage, decoration, pageRegion }
    public var role: Role

    public init(path: String, alt: String = "", size: CGSize? = nil, inline: Bool = false, tone: Tone = .unknown, role: Role = .body) {
        self.path = path
        self.alt = alt
        self.size = size
        self.inline = inline
        self.tone = tone
        self.role = role
    }
}

/// One block of a chapter.
public enum Block: Hashable, Sendable {
    /// `level` is 1 for the largest heading and 6 for the smallest.
    case heading([TextRun], level: Int = 2, style: BlockStyle = .plain)
    case paragraph([TextRun], style: BlockStyle = .plain)
    /// A picture stored inside the book file.
    case image(Picture)
    case separator
    /// An empty line the book put between two blocks. Always kept, so block numbers never depend on a
    /// setting; "Remove blank lines and extra spaces" only stops drawing it.
    case blank

    /// A heading of plain text.
    public static func heading(_ text: String, level: Int = 2, style: BlockStyle = .plain) -> Block {
        .heading([TextRun(text)], level: level, style: style)
    }

    /// A picture known only by its place in the book.
    public static func image(_ path: String) -> Block { .image(Picture(path: path)) }

    /// Plain text of the block; empty for images, separators and blank lines.
    public var plainText: String {
        switch self {
        case .heading(let runs, _, _), .paragraph(let runs, _): runs.plainText
        case .image, .separator, .blank: ""
        }
    }

    /// The runs of a heading or a paragraph; empty for the rest.
    public var runs: [TextRun] {
        switch self {
        case .heading(let runs, _, _), .paragraph(let runs, _): runs
        case .image, .separator, .blank: []
        }
    }

    /// The style of a heading or a paragraph.
    public var style: BlockStyle? {
        switch self {
        case .heading(_, _, let style), .paragraph(_, let style): style
        case .image, .separator, .blank: nil
        }
    }

    /// The picture's place in the book, for a picture block.
    public var picturePath: String? {
        if case .image(let picture) = self { picture.path } else { nil }
    }
}

/// A font file that travels inside the book.
public struct BookFont: Hashable, Sendable {
    public var family: String
    public var bold: Bool
    public var italic: Bool
    /// Path of the font file inside the book, for `BookContent.resource(at:)`.
    public var path: String

    public init(family: String, bold: Bool = false, italic: Bool = false, path: String) {
        self.family = family
        self.bold = bold
        self.italic = italic
        self.path = path
    }
}

/// An entry of the table of contents.
public struct ChapterInfo: Hashable, Sendable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var title: String
    /// The app made this entry, not the book: the book had no contents here, so the text was cut at headings
    /// or into even parts, or the title is only a number such as "Section 3". The contents list marks it.
    public var automatic: Bool
    /// The app made up the title: "Part 3", "Section 2", or the book's title given to the text before the first
    /// heading. A part cut at a heading found in the text is `automatic` but keeps the heading as its title, and
    /// that title is the book's own. Only such titles are compared when two files of a book are matched
    /// (see `ChapterMatch`), since every file cut into parts has a "Part 1".
    public var madeUpTitle: Bool
    /// About how long the chapter is, in characters of text or bytes of its file; 0 when not known. Progress
    /// through the book counts chapters by it, so a short note and a long chapter are not one share each.
    public var weight: Int

    /// `madeUpTitle` left out is the same as `automatic`.
    public init(index: Int, title: String, automatic: Bool = false, madeUpTitle: Bool? = nil, weight: Int = 0) {
        self.index = index
        self.title = title
        self.automatic = automatic
        self.madeUpTitle = madeUpTitle ?? automatic
        self.weight = weight
    }
}

/// What a file told us about itself.
public struct BookMetadata: Sendable, Hashable {
    public var title: String
    public var author: String
    public var language: String?
    public var cover: Data?
    /// Identifiers the file carries, made comparable by `BookIdentifier.normalise`: "isbn:…", "uuid:…", "url:…".
    /// Two files with the same identifier are the same book.
    public var identifiers: [String]
    /// The series the book belongs to, as the file names it.
    public var series: String?
    /// The book's number in its series; it can be fractional ("2.5").
    public var seriesIndex: Double?
    /// The file had no title of its own, so `title` is its file name.
    public var titleFromFile: Bool

    public init(title: String, author: String, language: String? = nil, cover: Data? = nil, identifiers: [String] = [],
                series: String? = nil, seriesIndex: Double? = nil, titleFromFile: Bool = false) {
        self.title = title
        self.author = author
        self.language = language
        self.cover = cover
        self.identifiers = identifiers
        self.series = series
        self.seriesIndex = seriesIndex
        self.titleFromFile = titleFromFile
    }

    /// A series number as files write it: "2", "2.5" or "2,5". Nil when it is not a number.
    public static func seriesIndex(_ text: String?) -> Double? {
        guard let text else { return nil }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(clean), value.isFinite else { return nil }
        return value
    }
}

/// How one file should be read, when the reader chose something other than what the app works out by itself.
/// `nil` means "decide automatically".
public struct OpenOptions: Hashable, Sendable, Codable {
    /// The text encoding of a plain text file.
    public var encoding: TextEncoding?
    /// How the text is cut into chapters.
    public var split: SplitRule?
    /// Heading lines set as text that follow one another ("Chapter 255", then "Chapter 255 - The true
    /// strength") start one chapter. Files added before this came in are cut as they were, so the chapters
    /// their places were saved in stay the same; nil there.
    public var joinsHeadingLines: Bool?
    /// A file that is not well-formed is mended and read to its end, not only up to its first mistake. Files
    /// added before were read up to the mistake, and keep those chapters; nil there.
    public var mendsMarkup: Bool?
    /// Heading lines set as text are found by the patterns of the book's language too ("Том 2", "Chp. 12",
    /// "第12話", "1. fejezet"), not only the first English, East Slavic and Chinese ones. Files added before keep
    /// the chapters they were cut into, so their places stay on the same text, until the reader rebuilds the
    /// contents; nil there.
    public var findsHeadingsByLanguage: Bool?
    /// Which parser generation cut this file. nil = generation 0, the one every file added so far was read with.
    /// A later generation may put other text into the blocks (footnote numbers for "[^1]", "☐" for "[ ]") or cut
    /// other chapters, so saved places move to it only through `LibraryStore` (see `ParserGeneration`).
    public var model: Int?

    /// `findsHeadingsByLanguage` left out follows the other two: options of a file added before, with both nil,
    /// keep the first headings too; new options find them by language.
    public init(encoding: TextEncoding? = nil, split: SplitRule? = nil, joinsHeadingLines: Bool? = true, mendsMarkup: Bool? = true,
                findsHeadingsByLanguage: Bool? = nil, model: Int? = nil) {
        self.encoding = encoding
        self.split = split
        self.joinsHeadingLines = joinsHeadingLines
        self.mendsMarkup = mendsMarkup
        self.findsHeadingsByLanguage = findsHeadingsByLanguage ?? (joinsHeadingLines == nil && mendsMarkup == nil ? nil : true)
        self.model = model
    }

    /// The parser generation the file is read with: 0 when `model` says nothing.
    public var generation: Int { max(model ?? 0, 0) }

    /// The same options for another parser generation; generation 0 is written as nil, so options of generation 0
    /// stay byte for byte as files added before kept them.
    public func with(model generation: Int) -> OpenOptions {
        var copy = self
        copy.model = generation > 0 ? generation : nil
        return copy
    }

    /// Heading lines are found by the patterns of the book's language: asked for, and the file is cut at all.
    /// A file read `.original` is cut, if ever, as it was before, so the places saved in it stay put.
    public var headingsByLanguage: Bool { findsHeadingsByLanguage == true && split != .original }

    /// True when nothing is chosen and the file is read the usual way.
    public var isAutomatic: Bool { encoding == nil && (split == nil || split == .automatic) }
}

/// Parser generations: which way a file is read into blocks and chapters. Generation 0 is how every file added so far was read.
public enum ParserGeneration {
    /// The newest generation this build's readers know.
    public static let newest = 1
    /// The generation this release writes: for new imports, and the one existing files are moved to.
    /// **The release switch.** 0 in release N (off); release N+1 sets it to 1.
    public static let writtenByThisRelease = 0
}

/// How a text with no contents of its own is cut into chapters.
public enum SplitRule: Hashable, Codable, Sendable {
    /// Chapter headings when the text has at least two, else even parts.
    case automatic
    /// Only at chapter headings, however few there are.
    case headings
    /// Even parts of about so many thousand characters, cut where a paragraph ends.
    case size(Int)
    /// The chapters the file itself has, never cut: how files added before contents were built
    /// automatically were read, so places saved in them stay on the same text. A plain text file, which
    /// was always cut, is cut exactly as it was then, by the first, looser rule for headings.
    case original

    /// Part sizes, in thousands of characters, offered to the reader.
    public static let sizes = [5, 10, 20, 50]
}

/// Text encodings a plain text file may be in. The raw value is the usual name of the encoding.
public enum TextEncoding: String, CaseIterable, Codable, Sendable {
    case utf8 = "utf-8"
    case utf16 = "utf-16"
    case windows1251 = "windows-1251"
    case koi8r = "koi8-r"
    case koi8u = "koi8-u"
    case iso88595 = "iso-8859-5"
    case macCyrillic = "x-mac-cyrillic"
    case cp866 = "ibm866"
    case windows1252 = "windows-1252"
    case iso88591 = "iso-8859-1"
    case windows1250 = "windows-1250"
    case iso88592 = "iso-8859-2"
    case windows1253 = "windows-1253"
    case windows1254 = "windows-1254"
    case shiftJIS = "shift_jis"
    case eucJP = "euc-jp"
    case gb18030 = "gb18030"
    case big5 = "big5"
    case eucKR = "euc-kr"

    /// The name shown in the encoding picker.
    public var label: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        case .windows1251: "Windows-1251"
        case .koi8r: "KOI8-R"
        case .koi8u: "KOI8-U"
        case .iso88595: "ISO-8859-5"
        case .macCyrillic: "Mac Cyrillic"
        case .cp866: "DOS-866"
        case .windows1252: "Windows-1252"
        case .iso88591: "ISO-8859-1"
        case .windows1250: "Windows-1250"
        case .iso88592: "ISO-8859-2"
        case .windows1253: "Windows-1253"
        case .windows1254: "Windows-1254"
        case .shiftJIS: "Shift JIS"
        case .eucJP: "EUC-JP"
        case .gb18030: "GB 18030"
        case .big5: "Big5"
        case .eucKR: "EUC-KR"
        }
    }

    /// The languages the encoding is for, as a short hint under the name.
    public var script: String {
        switch self {
        case .utf8, .utf16: "All languages"
        case .windows1251, .iso88595, .macCyrillic, .cp866: "Cyrillic"
        case .koi8r: "Russian"
        case .koi8u: "Ukrainian"
        case .windows1252, .iso88591: "Western European"
        case .windows1250, .iso88592: "Central European"
        case .windows1253: "Greek"
        case .windows1254: "Turkish"
        case .shiftJIS, .eucJP: "Japanese"
        case .gb18030: "Chinese, Simplified"
        case .big5: "Chinese, Traditional"
        case .eucKR: "Korean"
        }
    }

    public var stringEncoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16: .utf16
        case .windows1251: .windowsCP1251
        case .koi8r: Self.foundation(.KOI8_R)
        case .koi8u: Self.foundation(.KOI8_U)
        case .iso88595: Self.foundation(.isoLatinCyrillic)
        case .macCyrillic: Self.foundation(.macCyrillic)
        case .cp866: Self.foundation(.dosRussian)
        case .windows1252: .windowsCP1252
        case .iso88591: .isoLatin1
        case .windows1250: .windowsCP1250
        case .iso88592: .isoLatin2
        case .windows1253: .windowsCP1253
        case .windows1254: .windowsCP1254
        case .shiftJIS: .shiftJIS
        case .eucJP: .japaneseEUC
        case .gb18030: Self.foundation(.GB_18030_2000)
        case .big5: Self.foundation(.big5)
        case .eucKR: Self.foundation(.EUC_KR)
        }
    }

    /// The case for a Foundation encoding, when it is one of ours.
    public init?(stringEncoding: String.Encoding) {
        if stringEncoding == .utf16BigEndian || stringEncoding == .utf16LittleEndian {
            self = .utf16
            return
        }
        guard let found = Self.allCases.first(where: { $0.stringEncoding == stringEncoding }) else { return nil }
        self = found
    }

    /// Reads the bytes as text in this encoding, without a byte-order mark at the start. UTF-8 never fails:
    /// broken bytes become replacement characters. UTF-16 without a byte-order mark is taken as little-endian,
    /// as Windows writes it. `nil` when the bytes cannot be text in this encoding.
    public func decode(_ data: Data) -> String? {
        let text: String?
        switch self {
        case .utf8:
            text = String(decoding: data, as: UTF8.self)
        case .utf16:
            let marked = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
            text = String(data: data, encoding: marked ? .utf16 : .utf16LittleEndian)
        default:
            text = String(data: data, encoding: stringEncoding)
        }
        guard let text else { return nil }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    private static func foundation(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }
}

/// An opened book file. Chapters are loaded one at a time so a 2000-chapter book opens at once.
public protocol BookContent: Sendable {
    var metadata: BookMetadata { get }
    var chapters: [ChapterInfo] { get }
    func blocks(inChapter index: Int) throws -> [Block]
    func resource(at path: String) -> Data?
    /// Fonts the book carries with it; family names are compared without regard to case.
    var fonts: [BookFont] { get }
    /// Every chapter is one page of a book of fixed pages, titled by its page.
    var chaptersArePages: Bool { get }
    /// The chapter a file of the book is read into, for links that name the file; nil when the book does not know.
    func chapter(forPath path: String) -> Int?
    /// The chapter and block an inside link or an anchor leads to: "path#fragment", "#fragment" or "path". Nil when
    /// the book has no such place. Looked up only when a link is followed.
    func locate(_ reference: String) -> (chapter: Int, block: Int)?
    /// The body of a note, to show over the text; nil when the book has none under that id.
    func note(_ id: String) -> [Block]?
}

public extension BookContent {
    var fonts: [BookFont] { [] }
    var chaptersArePages: Bool { false }
    func chapter(forPath path: String) -> Int? { nil }

    /// Finds the fragment among the anchors of the blocks and runs: in the chapter the path names first, then in
    /// every chapter in order. A path alone is the start of its chapter.
    func locate(_ reference: String) -> (chapter: Int, block: Int)? {
        let (path, fragment) = BookReference.split(reference)
        let named = path.flatMap { chapter(forPath: $0) }
        guard let fragment else { return named.map { ($0, 0) } }
        var order = Array(chapters.indices)
        if let named, let at = order.firstIndex(of: named) {
            order.remove(at: at)
            order.insert(named, at: 0)
        }
        for chapter in order {
            guard let blocks = try? self.blocks(inChapter: chapter) else { continue }
            if let block = BookReference.block(anchored: fragment, in: blocks) { return (chapter, block) }
        }
        return named.map { ($0, 0) }
    }

    /// The blocks at the note's place: the blocks of its body when the parser marked one, else the block the id
    /// points at and the few after it that belong to it.
    func note(_ id: String) -> [Block]? {
        guard let place = locate(id), let blocks = try? self.blocks(inChapter: place.chapter) else { return nil }
        return BookReference.noteBody(in: blocks, from: place.block)
    }
}

/// Helpers for inside links and notes, shared by every reader.
public enum BookReference {
    /// "path#fragment" in its two halves; an empty half is nil. The fragment is percent-decoded.
    public static func split(_ reference: String) -> (path: String?, fragment: String?) {
        guard let hash = reference.firstIndex(of: "#") else { return (reference.isEmpty ? nil : reference, nil) }
        let path = String(reference[..<hash])
        let fragment = String(reference[reference.index(after: hash)...])
        return (path.isEmpty ? nil : path, fragment.isEmpty ? nil : (fragment.removingPercentEncoding ?? fragment))
    }

    /// The first block that carries the anchor, on the block or on one of its runs.
    public static func block(anchored anchor: String, in blocks: [Block]) -> Int? {
        blocks.firstIndex { block in
            guard let style = block.style else { return false }
            if style.anchors.contains(anchor) { return true }
            if case .noteBody(let id)? = style.role, id == anchor { return true }
            return block.runs.contains { $0.anchor == anchor }
        }
    }

    /// Where in a block an anchor stands, in UTF-16 units of its plain text: the start of the run that carries it, 0
    /// when the block itself carries it or no run does.
    public static func offset(of anchor: String, in block: Block) -> Int {
        var start = 0
        for run in block.runs {
            if run.anchor == anchor { return start }
            start += run.text.utf16.count
        }
        return 0
    }

    /// A note's body from `start`: the blocks marked as the body of one note, or the block there and those after it up
    /// to the next heading, the next anchored block or an empty line, at most eight.
    public static func noteBody(in blocks: [Block], from start: Int) -> [Block]? {
        guard blocks.indices.contains(start) else { return nil }
        var body: [Block] = []
        if case .noteBody(let id)? = blocks[start].style?.role {
            var index = start
            while index < blocks.count, case .noteBody(let own)? = blocks[index].style?.role, own == id {
                body.append(blocks[index])
                index += 1
            }
            return body
        }
        var index = start
        while index < blocks.count, body.count < 8 {
            let block = blocks[index]
            if index > start {
                if case .heading = block { break }
                if case .blank = block { break }
                if let style = block.style, !style.anchors.isEmpty || style.role != nil { break }
                if block.runs.first?.anchor != nil { break }
            }
            switch block {
            case .paragraph: body.append(block)
            case .heading where index == start: body.append(block)
            default: break
            }
            index += 1
        }
        return body.isEmpty ? nil : body
    }
}

/// Several files read as one book: chapter numbers run through all of them.
public struct CombinedContent: BookContent {
    public let parts: [any BookContent]
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let offsets: [Int]
    /// The first chapter of each part that is shown, in the part's own numbering.
    private let starts: [Int]
    /// The chapters of each part that are shown, in the part's own numbering.
    public let shownRanges: [Range<Int>]

    /// Every chapter of every part, in order.
    public init(parts: [any BookContent]) {
        self.init(parts: parts, shown: parts.map { (0..<$0.chapters.count, [:]) })
    }

    /// The parts as the book's files describe them: chapters a newer file also has are left out, and
    /// titles the reader changed replace the file's own. `files` are in the same order as `parts`.
    public init(parts: [any BookContent], files: [BookFile]) {
        self.init(parts: parts, shown: parts.enumerated().map { index, part in
            let count = part.chapters.count
            guard files.indices.contains(index) else { return (0..<count, [:]) }
            let file = files[index]
            let lower = min(max(file.hiddenLeading, 0), count)
            return (lower..<max(lower, count - max(file.hiddenTrailing, 0)), file.titles)
        })
    }

    private init(parts: [any BookContent], shown: [(range: Range<Int>, titles: [Int: String])]) {
        self.parts = parts
        self.metadata = parts.first?.metadata ?? BookMetadata(title: "", author: "")
        var all: [ChapterInfo] = []
        var offsets: [Int] = []
        // Pages of several files are numbered through the whole book, as the reader shows them: each file's own
        // "Page 3" would name two pages alike.
        let numbered = parts.count > 1 && parts.allSatisfy(\.chaptersArePages)
        for (part, show) in zip(parts, shown) {
            offsets.append(all.count)
            for local in show.range {
                let chapter = part.chapters[local]
                let renamed = show.titles[local].flatMap { $0.isEmpty ? nil : $0 }
                let own = numbered ? "Page \(all.count + 1)" : chapter.title
                all.append(ChapterInfo(index: all.count, title: renamed ?? own, automatic: renamed == nil && chapter.automatic,
                                       madeUpTitle: renamed == nil && chapter.madeUpTitle, weight: chapter.weight))
            }
        }
        self.chapters = all
        self.offsets = offsets
        self.starts = shown.map(\.range.lowerBound)
        self.shownRanges = shown.map(\.range)
    }

    /// Returns the part that owns a chapter and the chapter's index inside that part, in the part's own numbering.
    public func locate(_ index: Int) -> (part: Int, local: Int)? {
        guard index >= 0, index < chapters.count else { return nil }
        let part = offsets.lastIndex { $0 <= index } ?? 0
        return (part, index - offsets[part] + starts[part])
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        guard let place = locate(index) else { return [] }
        let links = parts.count > 1
        return try parts[place.part].blocks(inChapter: place.local).map { Self.prefixed($0, part: place.part, links: links) }
    }

    /// A picture's path carries the part it comes from; so do the targets of links and notes (`links`) in a book of
    /// several parts, whose files often share their names ("Text/chapter1.xhtml" in every volume of a series). Only
    /// where a link leads changes: the text, the blocks and so every place stay as the part has them.
    private static func prefixed(_ block: Block, part: Int, links: Bool) -> Block {
        switch block {
        case .image(var picture):
            picture.path = "\(part):\(picture.path)"
            return .image(picture)
        case .heading(let runs, let level, let style) where links:
            guard let runs = linksPrefixed(runs, part: part) else { return block }
            return .heading(runs, level: level, style: style)
        case .paragraph(let runs, let style) where links:
            guard let runs = linksPrefixed(runs, part: part) else { return block }
            return .paragraph(runs, style: style)
        default:
            return block
        }
    }

    /// The runs with the part before the target of each inside link and note; nil when none has one, so most blocks
    /// are not copied.
    private static func linksPrefixed(_ runs: [TextRun], part: Int) -> [TextRun]? {
        var changed: [TextRun]?
        for index in runs.indices {
            let moved: Link
            switch runs[index].link {
            case .inside(let path, let fragment)?: moved = .inside(path: "\(part):\(path)", fragment: fragment)
            case .note(let id)?: moved = .note(id: "\(part):\(id)")
            case .external?, nil: continue
            }
            if changed == nil { changed = runs }
            changed?[index].link = moved
        }
        return changed
    }

    /// A reference a link of one part carries, "2:path#fragment", as that part and its own reference. A reference
    /// without a part (a book of one part, or a link made before links carried their part) has none.
    private func split(_ reference: String) -> (part: Int?, reference: String) {
        guard parts.count > 1, let colon = reference.firstIndex(of: ":"), let part = Int(reference[..<colon]),
              parts.indices.contains(part) else { return (nil, reference) }
        return (part, String(reference[reference.index(after: colon)...]))
    }

    /// The parts to look in for a reference: only its own when it names one (the volumes of a series name their
    /// files alike), else all in order.
    private func order(first: Int?) -> [Int] {
        first.map { [$0] } ?? Array(parts.indices)
    }

    /// The chapter of the whole book that shows a part's own chapter; nil when it is hidden.
    private func global(part: Int, local: Int) -> Int? {
        guard shownRanges[part].contains(local) else { return nil }
        return offsets[part] + local - starts[part]
    }

    /// The chapter a file of the book is read into, in the part the path names.
    public func chapter(forPath path: String) -> Int? {
        let (own, local) = split(path)
        for number in order(first: own) {
            if let found = parts[number].chapter(forPath: local), let chapter = global(part: number, local: found) { return chapter }
        }
        return nil
    }

    public func locate(_ reference: String) -> (chapter: Int, block: Int)? {
        let (own, local) = split(reference)
        for number in order(first: own) {
            if let found = parts[number].locate(local), let chapter = global(part: number, local: found.chapter) { return (chapter, found.block) }
        }
        return nil
    }

    /// A note of one part comes from that part alone: the other volumes of a series have notes of the same names.
    public func note(_ id: String) -> [Block]? {
        let (own, local) = split(id)
        for number in order(first: own) {
            if let body = parts[number].note(local) { return body.map { Self.prefixed($0, part: number, links: parts.count > 1) } }
        }
        return nil
    }

    public var fonts: [BookFont] {
        parts.enumerated().flatMap { index, part in
            part.fonts.map { BookFont(family: $0.family, bold: $0.bold, italic: $0.italic, path: "\(index):\($0.path)") }
        }
    }

    public func resource(at path: String) -> Data? {
        guard let colon = path.firstIndex(of: ":"), let part = Int(path[..<colon]), parts.indices.contains(part)
        else { return nil }
        return parts[part].resource(at: String(path[path.index(after: colon)...]))
    }
}

public extension ReadingPosition {
    /// Finds this position in a book whose chapters may have moved since it was saved:
    /// same index if the title still matches, else the chapter with the saved title, else the saved index.
    func resolvedChapter(in chapters: [ChapterInfo]) -> Int {
        guard !chapters.isEmpty else { return 0 }
        let clamped = min(max(chapter, 0), chapters.count - 1)
        if chapterTitle.isEmpty || chapters[clamped].title == chapterTitle { return clamped }
        // A title the app made up ("Page 3", "Part 2") names other chapters alike; the index is the better guide.
        if chapters[clamped].madeUpTitle { return clamped }
        return chapters.first { $0.title == chapterTitle }?.index ?? clamped
    }

    /// The saved character offset inside `resolved`, when that block is still the one that was saved:
    /// the same text at its start and long enough to hold the offset. Otherwise 0, the start of the block.
    func resolvedOffset(in blocks: [Block], resolved: Int) -> Int {
        guard let offset, offset > 0, blocks.indices.contains(resolved) else { return 0 }
        let text = blocks[resolved].plainText
        guard snippet.isEmpty ? resolved == block : text.hasPrefix(snippet) else { return 0 }
        return offset < text.utf16.count ? offset : 0
    }

    /// Finds the saved block inside the chapter by its text; falls back to the fraction.
    func resolvedBlock(in blocks: [Block]) -> Int {
        guard !blocks.isEmpty else { return 0 }
        if !snippet.isEmpty {
            if blocks.indices.contains(block), blocks[block].plainText.hasPrefix(snippet) { return block }
            if let found = blocks.firstIndex(where: { $0.plainText.hasPrefix(snippet) }) { return found }
        }
        if blocks.indices.contains(block), snippet.isEmpty { return block }
        // The share of the chapter counts characters, as the reader saves it.
        let lengths = blocks.map { ($0.plainText as NSString).length }
        let total = lengths.reduce(0, +)
        let share = fractionInChapter.unitClamped
        guard total > 0 else { return min(Int(share * Double(blocks.count)), blocks.count - 1) }
        var left = Int(share * Double(total))
        for (index, length) in lengths.enumerated() {
            if left < length { return index }
            left -= length
        }
        return blocks.count - 1
    }
}

public extension BinaryFloatingPoint {
    /// Clamps finite values to `0...1`, mapping non-finite values (`NaN`, `±infinity`) to `0`.
    @inlinable
    var unitClamped: Self {
        guard isFinite else { return 0 }
        return min(max(self, 0), 1)
    }
}

/// True for ASCII, Unicode, no-break, and line-breaking whitespace UTF-16 code units.
@inlinable
public func isReaderSpace(_ unit: UInt16) -> Bool {
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0xA0 || unit == 0x3000
        || (unit >= 0x2000 && unit <= 0x200A) || unit == 0x2028 || unit == 0x2029
}
