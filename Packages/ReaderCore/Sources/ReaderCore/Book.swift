import Foundation

/// Reading status of a book. Drives the colour of the ribbon on the cover.
public enum ReadingStatus: String, Codable, CaseIterable, Sendable, Identifiable {
    case reading, toRead, paused, finished, dropped

    public var id: String { rawValue }
}

/// File formats the app can open: reflowable text, and books of fixed pages (`isPaged`).
/// New cases only ever go at the end of the list and keep their raw value, so stored libraries stay readable.
public enum BookFormat: String, Codable, Sendable, CaseIterable {
    case epub, fb2, fb2zip, txt
    /// Mobipocket and the older Kindle files: .mobi, .prc, .azw and Palm .pdb books.
    case mobi
    /// Kindle Format 8 (.azw3).
    case azw3
    case chm, docx, odt, rtf, html, mhtml, markdown, umd
    /// Books of fixed pages: PDF, DjVu and comic book archives (ZIP, RAR, 7z of pictures).
    case pdf, djvu, cbz, cbr, cb7

    /// The file name endings of each format, longest first where one ends another.
    static let endings: [(String, BookFormat)] = [
        (".fb2.zip", .fb2zip), (".fbz", .fb2zip), (".epub", .epub), (".fb2", .fb2), (".txt", .txt),
        (".azw3", .azw3), (".mobi", .mobi), (".prc", .mobi), (".azw", .mobi), (".pdb", .mobi),
        (".chm", .chm), (".docx", .docx), (".odt", .odt), (".fodt", .odt), (".rtf", .rtf),
        (".xhtml", .html), (".html", .html), (".htm", .html), (".mhtml", .mhtml), (".mht", .mhtml),
        (".markdown", .markdown), (".md", .markdown), (".umd", .umd),
        (".pdf", .pdf), (".djvu", .djvu), (".djv", .djvu), (".cbz", .cbz), (".cbr", .cbr), (".cb7", .cb7),
    ]

    /// Detects the format from a file name, including double extensions such as `.fb2.zip`.
    public init?(fileName: String) {
        let lower = fileName.lowercased()
        guard let found = Self.endings.first(where: { lower.hasSuffix($0.0) && lower.count > $0.0.count }) else { return nil }
        self = found.1
    }

    /// Every file name extension a book can have, without the dot, as for a file picker.
    public static var fileExtensions: [String] { endings.map { String($0.0.dropFirst()) } }

    /// The name without the ending that makes it a book, or the name itself when it has none.
    public static func stem(of fileName: String) -> String {
        let lower = fileName.lowercased()
        guard let found = endings.first(where: { lower.hasSuffix($0.0) && lower.count > $0.0.count }) else { return fileName }
        return String(fileName.dropLast(found.0.count))
    }

    public var fileExtension: String {
        switch self {
        case .epub: "epub"
        case .fb2: "fb2"
        case .fb2zip: "fb2.zip"
        case .txt: "txt"
        case .mobi: "mobi"
        case .azw3: "azw3"
        case .chm: "chm"
        case .docx: "docx"
        case .odt: "odt"
        case .rtf: "rtf"
        case .html: "html"
        case .mhtml: "mhtml"
        case .markdown: "md"
        case .umd: "umd"
        case .pdf: "pdf"
        case .djvu: "djvu"
        case .cbz: "cbz"
        case .cbr: "cbr"
        case .cb7: "cb7"
        }
    }

    /// The format's name as the shelf shows it.
    public var label: String {
        switch self {
        case .fb2zip: "FB2"
        case .azw3: "AZW3"
        case .markdown: "Markdown"
        case .djvu: "DjVu"
        default: fileExtension.uppercased()
        }
    }

    /// The format carries chapters of its own. Plain text and documents do not: for them "as the book has
    /// them" is the same as cutting automatically.
    public var hasOwnChapters: Bool {
        switch self {
        case .txt, .docx, .odt, .rtf, .html, .mhtml, .markdown: false
        default: true
        }
    }

    /// The book is made of fixed pages, drawn as pictures, not text set by the reader. Each page of such a file
    /// is one "chapter" of the book, so places, progress and the chapter count go by pages.
    public var isPaged: Bool {
        switch self {
        case .pdf, .djvu, .cbz, .cbr, .cb7: true
        default: false
        }
    }

    /// A comic book archive: pages are pictures with no text behind them.
    public var isComic: Bool {
        switch self {
        case .cbz, .cbr, .cb7: true
        default: false
        }
    }

    /// How a file of this format is read; only files of one kind make one book.
    public var kind: BookKind {
        isComic ? .pictures : isPaged ? .pages : .text
    }
}

/// How the files of a book are read: as text set by the reader, as fixed pages with text behind them (PDF, DjVu),
/// or as pictures (comics). A book joins files of one kind only: a PDF attached to a book of text would be read as
/// pages of plain text, and the text of an EPUB cannot be drawn as pages.
public enum BookKind: Sendable, Hashable {
    case text, pages, pictures
}

/// One imported file. A book owns one or more of them, in reading order.
public struct BookFile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Name of the file as the user imported it.
    public var originalName: String
    /// Name of the stored copy inside the library folder.
    public var storedName: String
    public var format: BookFormat
    /// Chapters the file itself has, shown or not.
    public var chapterCount: Int
    public var byteCount: Int
    public var added: Date
    /// The text encoding and the way of cutting chapters the reader chose for this file.
    public var options: OpenOptions
    /// Chapters at the start of the file that are not shown, because the file before it in the book has them too
    /// and that one is newer.
    public var hiddenLeading: Int
    /// Chapters at the end of the file that are not shown, because the file after it in the book has them too
    /// and that one is newer.
    public var hiddenTrailing: Int
    /// Chapter titles the reader changed, by the chapter's index in this file.
    public var titles: [Int: String]
    /// The app built the contents of this file, because the file had none of its own.
    public var automatic: Bool

    public init(id: UUID = UUID(), originalName: String, storedName: String, format: BookFormat,
                chapterCount: Int, byteCount: Int, added: Date = .now, options: OpenOptions = OpenOptions(),
                hiddenLeading: Int = 0, hiddenTrailing: Int = 0, titles: [Int: String] = [:], automatic: Bool = false) {
        self.id = id
        self.originalName = originalName
        self.storedName = storedName
        self.format = format
        self.chapterCount = chapterCount
        self.byteCount = byteCount
        self.added = added
        self.options = options
        self.hiddenLeading = hiddenLeading
        self.hiddenTrailing = hiddenTrailing
        self.titles = titles
        self.automatic = automatic
    }

    private enum CodingKeys: String, CodingKey {
        case id, originalName, storedName, format, chapterCount, byteCount, added, options, hiddenLeading, hiddenTrailing, titles, automatic
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        originalName = try c.decode(String.self, forKey: .originalName)
        storedName = try c.decode(String.self, forKey: .storedName)
        format = try c.decode(BookFormat.self, forKey: .format)
        chapterCount = try c.decode(Int.self, forKey: .chapterCount)
        byteCount = try c.decode(Int.self, forKey: .byteCount)
        added = try c.decode(Date.self, forKey: .added)
        // Files added before contents were built automatically keep the chapters they had, so the places
        // saved in them stay on the same text. "Rebuild contents" can cut them later.
        options = try c.decodeIfPresent(OpenOptions.self, forKey: .options) ?? OpenOptions(split: .original)
        hiddenLeading = try c.decodeIfPresent(Int.self, forKey: .hiddenLeading) ?? 0
        hiddenTrailing = try c.decodeIfPresent(Int.self, forKey: .hiddenTrailing) ?? 0
        titles = try c.decodeIfPresent([Int: String].self, forKey: .titles) ?? [:]
        automatic = try c.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
    }

    /// Chapters of this file that the book shows: all but those a newer file has as well.
    public var visibleCount: Int { visibleRange.count }

    /// Indices, in this file, of the chapters the book shows.
    public var visibleRange: Range<Int> {
        let lower = min(max(hiddenLeading, 0), chapterCount)
        return lower..<max(lower, chapterCount - max(hiddenTrailing, 0))
    }
}

/// Where a book's cover picture came from. A cover the reader chose (`user`, `playground`) is never replaced by a
/// lesser copy of itself; a file's own cover can always be taken from the file again.
public enum CoverSource: String, Codable, Sendable, Hashable {
    /// The picture the book's file carries.
    case file
    /// A picture the reader picked.
    case user
    /// A cover the reader made in the cover playground.
    case playground
}

/// A book on the shelf. Progress belongs to the book, never to a single file.
public struct Book: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var author: String
    public var status: ReadingStatus
    public var files: [BookFile] {
        // Other files or other contents weigh the chapters differently: the share kept with the place no longer holds.
        didSet { if files != oldValue { position?.bookFraction = nil } }
    }
    public var position: ReadingPosition?
    public var added: Date
    public var lastRead: Date?
    /// Stored cover image name, if the file carried a cover.
    public var coverName: String?
    /// Seed for the generated cover used when there is no image.
    public var coverSeed: UInt64
    /// A tiny likeness of the cover picture (ThumbHash, base64), drawn while the picture is not on this device yet.
    /// Nil for a cover chosen before it was kept, or by a version that does not send it.
    public var coverThumb: String?
    /// Where the cover picture came from; nil when it is not known.
    public var coverSource: CoverSource?
    /// Places the reader marked, newest first.
    public var bookmarks: [Bookmark]
    /// Passages the reader highlighted, with their notes, newest first.
    public var highlights: [Highlight]
    /// Words the reader has the book show or say differently, in the order they apply.
    public var replacements: [TextReplacement]
    /// Identifiers its files carry ("isbn:…", "uuid:…", "url:…"), to recognise more files of the same book.
    public var identifiers: [String]
    /// A small fingerprint of the cover the file carried, to recognise the same cover on another file.
    public var coverPrint: UInt64?
    /// The reader asked to keep this book apart ("Keep separate", "Split off"): files are no longer joined to it,
    /// and it is not joined to another book, unless the reader merges it by hand.
    public var apart = false
    /// The series the book belongs to, if any.
    public var series: String?
    /// The book's number in its series; it can be fractional.
    public var seriesIndex: Double?
    /// The title came from the file name, not from the book, so the shelf shows it as a raw file name.
    public var untitled: Bool
    /// The reader arranged the files by hand: their order and the chapters each one hides stay as they are, and
    /// nothing rearranges them by itself. New files are added at the end, fully shown.
    public var manualLayout: Bool
    /// When the book was marked finished; nil for a book not finished, or finished before the date was kept.
    public var finished: Date?
    /// When each synced part of the book ("meta", "layout", "status", "replacements") was last edited, on this
    /// device or on the device it came from. Sync keeps the later edit; a part with no date was not edited since
    /// these dates were kept. The library sets them; the reading position goes by `lastRead`.
    public var edited: [String: Date] = [:]
    /// How the reader wants this book's pages shown, for a book of fixed pages. Nil, or a field of it nil, takes
    /// the setting of the book's series, then the app's own.
    public var pageSettings: PageSettings?

    public init(id: UUID = UUID(), title: String, author: String, status: ReadingStatus = .toRead,
                files: [BookFile], position: ReadingPosition? = nil, added: Date = .now,
                lastRead: Date? = nil, coverName: String? = nil, coverSeed: UInt64 = 0, bookmarks: [Bookmark] = [],
                highlights: [Highlight] = [], replacements: [TextReplacement] = [], identifiers: [String] = [],
                coverPrint: UInt64? = nil, series: String? = nil, seriesIndex: Double? = nil, untitled: Bool = false,
                manualLayout: Bool = false, finished: Date? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.status = status
        self.files = files
        self.position = position
        self.added = added
        self.lastRead = lastRead
        self.coverName = coverName
        self.coverSeed = coverSeed
        self.bookmarks = bookmarks
        self.highlights = highlights
        self.replacements = replacements
        self.identifiers = identifiers
        self.coverPrint = coverPrint
        self.series = series
        self.seriesIndex = seriesIndex
        self.untitled = untitled
        self.manualLayout = manualLayout
        self.finished = finished
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, author, status, files, position, added, lastRead, coverName, coverSeed, bookmarks, highlights, replacements,
             identifiers, coverPrint, apart, series, seriesIndex, untitled, manualLayout, finished, edited, pageSettings,
             coverThumb, coverSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        author = try c.decode(String.self, forKey: .author)
        status = try c.decode(ReadingStatus.self, forKey: .status)
        files = try c.decode([BookFile].self, forKey: .files)
        position = try c.decodeIfPresent(ReadingPosition.self, forKey: .position)
        added = try c.decode(Date.self, forKey: .added)
        lastRead = try c.decodeIfPresent(Date.self, forKey: .lastRead)
        coverName = try c.decodeIfPresent(String.self, forKey: .coverName)
        coverSeed = try c.decode(UInt64.self, forKey: .coverSeed)
        // Libraries saved before bookmarks existed have none.
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        highlights = try c.decodeIfPresent([Highlight].self, forKey: .highlights) ?? []
        replacements = try c.decodeIfPresent([TextReplacement].self, forKey: .replacements) ?? []
        identifiers = try c.decodeIfPresent([String].self, forKey: .identifiers) ?? []
        coverPrint = try c.decodeIfPresent(UInt64.self, forKey: .coverPrint)
        apart = try c.decodeIfPresent(Bool.self, forKey: .apart) ?? false
        series = try c.decodeIfPresent(String.self, forKey: .series)
        seriesIndex = try c.decodeIfPresent(Double.self, forKey: .seriesIndex)
        // Libraries saved before this flag existed: a plain text title, or one equal to the file's name,
        // came from the file.
        untitled = try c.decodeIfPresent(Bool.self, forKey: .untitled) ?? Self.titleIsFileName(title, author: author, files.first)
        manualLayout = try c.decodeIfPresent(Bool.self, forKey: .manualLayout) ?? false
        // Books finished before the date was kept have none, so they count in no year.
        finished = try c.decodeIfPresent(Date.self, forKey: .finished)
        edited = try c.decodeIfPresent([String: Date].self, forKey: .edited) ?? [:]
        // Settings written by a later version may hold a value this one does not know: the book still loads.
        // Read field by field; nothing readable chosen is no settings, as format 2 reads them.
        pageSettings = ((try? c.decodeIfPresent(PageSettings.self, forKey: .pageSettings)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        coverThumb = try? c.decodeIfPresent(String.self, forKey: .coverThumb)
        // A source a later version adds is read as unknown, not as a library that cannot load.
        coverSource = (try? c.decodeIfPresent(String.self, forKey: .coverSource)).flatMap(CoverSource.init(rawValue:))
    }

    /// Whether `title` is only the name of `file`.
    static func titleIsFileName(_ title: String, author: String, _ file: BookFile?) -> Bool {
        guard let file else { return false }
        // Plain text is named by its file; "Author - Title" gives it a title and an author.
        if file.format == .txt { return author.trimmingCharacters(in: .whitespaces).isEmpty }
        let name = BookFormat.stem(of: file.originalName)
        let stem = BookMatcher.stripVolume(name).trimmingCharacters(in: .whitespacesAndNewlines)
        // A well-named file often carries its own title as its name; only a name that looks like a file's
        // ("lantern_road", "lr-2041") marks the book as having none.
        let looksLikeAFile = !stem.contains(" ") || stem.contains("_")
        return looksLikeAFile && title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(stem) == .orderedSame
    }

    /// "Name" or "Name, book 3" for the shelf; nil when the book is in no series, or in a collection rather than a
    /// series (`isInCollection`).
    public var seriesLabel: String? {
        guard !isInCollection else { return nil }
        return seriesKey
    }

    /// The series and number as the file names them, a collection or not: what tells two books of one title apart.
    private var seriesKey: String? {
        guard let name = series?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        guard let index = seriesIndex else { return name }
        return "\(name), book \(Self.number(index))"
    }

    /// The book's number in its series as written ("3", "2.5"); nil when it is in no series, has no number, or is
    /// in a collection, whose number is no volume of the book.
    public var seriesNumber: String? {
        guard !isInCollection else { return nil }
        return fileSeriesNumber
    }

    /// The number the file gives the book in its series or collection, as written.
    private var fileSeriesNumber: String? {
        guard let name = series?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, let index = seriesIndex else { return nil }
        return Self.number(index)
    }

    /// The file's "series" is a list the book was put in ("The BBC's 100 Greatest British Novels (2015)", number 11),
    /// not a series it is a volume of (`SeriesName.isCollection`).
    public var isInCollection: Bool {
        guard let name = series?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        return SeriesName.isCollection(name, number: seriesIndex)
    }

    /// The collection the file puts the book in, and its number there; nil for a book in a real series or in none.
    public var collection: (name: String, number: String?)? {
        guard isInCollection, let name = series?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return (name, fileSeriesNumber)
    }

    /// The books that share their title and author with another book on the shelf and that their series does not
    /// tell apart (two volumes of one long book whose files name no series): the shelf adds what does differ.
    public static func lookAlikes(_ books: [Book]) -> Set<Book.ID> {
        var groups: [String: [Book]] = [:]
        for book in books {
            groups[BookMatcher.normalise(book.title) + "|" + BookMatcher.normalise(book.author), default: []].append(book)
        }
        var out: Set<Book.ID> = []
        for group in groups.values where group.count > 1 {
            var bySeries: [String: [Book.ID]] = [:]
            for book in group { bySeries[book.seriesKey ?? "", default: []].append(book.id) }
            for ids in bySeries.values where ids.count > 1 { out.formUnion(ids) }
        }
        return out
    }

    /// 3 as "3", 2.5 as "2.5".
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    /// Chapters the book shows: those a newer file also has are counted once.
    public var chapterCount: Int { files.reduce(0) { $0 + $1.visibleCount } }

    /// The chapters of the whole book that a file holds, counted from 0; nil for a file of another book.
    public func chapterRange(ofFile id: BookFile.ID) -> Range<Int>? {
        var start = 0
        for file in files {
            if file.id == id { return start..<(start + file.visibleCount) }
            start += file.visibleCount
        }
        return nil
    }

    /// Progress through the whole book, 0...1.
    public var progress: Double {
        if status == .finished { return 1 }
        guard let position, chapterCount > 0 else { return 0 }
        let value = position.bookFraction ?? (Double(position.chapter) + position.fractionInChapter.unitClamped) / Double(chapterCount)
        return value.unitClamped
    }

    /// Key used to recognise the same book arriving in another file.
    public var matchKey: String { BookMatcher.key(title: title, author: author) }
}

/// Where the reader stopped. Stored as a text anchor so it survives a new file version.
///
/// In a book of fixed pages every page is a chapter: `chapter` is the page across all files of the book,
/// `fractionInChapter` how far down that page the top of the screen is (0 on a page turned whole), and `block`
/// and `offset` a place in the page's text, when it has one. See `ReadingPosition.page(_:within:)`.
public struct ReadingPosition: Codable, Hashable, Sendable {
    /// Chapter index across all files of the book.
    public var chapter: Int
    /// Block index inside the chapter.
    public var block: Int
    /// 0...1 inside the chapter; the fallback when the text anchor no longer matches.
    public var fractionInChapter: Double
    /// Title of the chapter when the position was saved.
    public var chapterTitle: String
    /// The first characters of the block, used to find the place again.
    public var snippet: String
    /// How many characters into the block the first line on screen starts, so the book reopens at that line
    /// and not at the start of a long paragraph. Nil in places saved before it was kept.
    /// Counted in UTF-16 units of the block's plain text (`Block.plainText`).
    public var offset: Int?
    /// How far through the whole book the place is, 0...1, as the reader counted it with the chapters' lengths.
    /// Nil in places saved before it was kept, and in places that are not the reader's own.
    public var bookFraction: Double?
    /// The exact character from the start of the chapter text (see `TextAnchor`), the first fully visible one on
    /// the reader's screen. It agrees with `block` and `offset`; when the file changed and they no longer agree,
    /// the snippet decides. Nil in places saved before it was kept.
    public var char: Int?

    public init(chapter: Int, block: Int, fractionInChapter: Double, chapterTitle: String = "", snippet: String = "", offset: Int? = nil,
                char: Int? = nil) {
        self.chapter = chapter
        self.block = block
        self.fractionInChapter = fractionInChapter
        self.chapterTitle = chapterTitle
        self.snippet = snippet
        self.offset = offset
        self.char = char
    }
}

/// A place the reader marked. It keeps the same text anchor as the reading position, so it survives a new file
/// version, and the words it starts with, so a list of bookmarks can show them.
public struct Bookmark: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var position: ReadingPosition
    /// The first words of the marked line, as the reader saw them.
    public var text: String
    public var created: Date

    public init(id: UUID = UUID(), position: ReadingPosition, text: String, created: Date = .now) {
        self.id = id
        self.position = position
        self.text = text
        self.created = created
    }

    /// Whether the bookmark lies on a screen that starts at `start` and ends before `end`, both given as
    /// (block, character offset) in `chapter`. With no end, only the exact line counts.
    public func lies(inChapter chapter: Int, from start: (block: Int, offset: Int), to end: (block: Int, offset: Int)?) -> Bool {
        guard position.chapter == chapter else { return false }
        let place = (position.block, position.offset ?? 0)
        guard place >= start else { return false }
        guard let end else { return place == start }
        return place < end
    }
}

/// A passage the reader highlighted, perhaps with a note. Its start is kept as a text anchor like the reading
/// position, and its words are kept too, so the passage is found again when the text is set differently.
public struct Highlight: Codable, Identifiable, Hashable, Sendable {
    /// The colours a highlight can have, in the order the reader is offered them.
    public static let colourCount = 4

    public var id: UUID
    /// Where the passage starts: its block, and the offset of its first character in that block.
    public var position: ReadingPosition
    /// How many characters the passage spans in its block.
    public var length: Int
    /// The words of the passage.
    public var text: String
    /// Index into the highlight colours.
    public var colour: Int
    /// The reader's note; empty when there is none.
    public var note: String
    public var created: Date

    public init(id: UUID = UUID(), position: ReadingPosition, length: Int, text: String, colour: Int = 0, note: String = "",
                created: Date = .now) {
        self.id = id
        self.position = position
        self.length = length
        self.text = text
        self.colour = colour
        self.note = note
        self.created = created
    }

    public var chapter: Int { position.chapter }
    public var block: Int { position.block }
    public var start: Int { position.offset ?? 0 }
    public var end: Int { start + length }
    public var hasNote: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Whether the passage holds a character of `block` in `chapter`.
    public func contains(chapter: Int, block: Int, offset: Int) -> Bool {
        self.chapter == chapter && self.block == block && offset >= start && offset < end
    }

    /// Whether the passage shares a character with the span from `start` to `end` of `block` in `chapter`.
    public func overlaps(chapter: Int, block: Int, from start: Int, to end: Int) -> Bool {
        self.chapter == chapter && self.block == block && start < self.end && self.start < end
    }
}
