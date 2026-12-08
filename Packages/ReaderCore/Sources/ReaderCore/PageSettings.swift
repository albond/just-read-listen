import Foundation

/// Which way the pages of a book of fixed pages follow one another.
public enum PageDirection: String, Codable, Sendable, CaseIterable {
    /// Pages turn to the left, as in most Western books.
    case leftToRight
    /// Pages turn to the right, as in manga and in Arabic and Hebrew books.
    case rightToLeft
    /// Written by older builds, where the scrolled column was a direction. It reads as the Scroll mode with the
    /// direction left open (`PageSettings.current`), and is still written for a book that scrolls with no direction
    /// chosen, so older builds keep showing it as a column.
    case vertical

    /// The directions a reader chooses from.
    public static let reading: [PageDirection] = [.leftToRight, .rightToLeft]

    /// The direction a language is written in, by the same rule the reader sets text by: right to left for
    /// Arabic, Hebrew, Persian, Urdu and the like; nil for every other language and for none.
    public static func reading(language: String?) -> PageDirection? {
        guard let language, !language.isEmpty else { return nil }
        return Locale.Language(identifier: language).characterDirection == .rightToLeft ? .rightToLeft : nil
    }
}

/// How a book of fixed pages moves, as the text of a reflowing book does: whole pages that turn (one column or
/// two), or one column that scrolls down.
public enum PageMode: String, Codable, Sendable, CaseIterable {
    case pages
    case scroll

    /// The mode a book opens in where nobody chose one: pages that turn when most of its pages are wide (spreads
    /// printed side by side), a scrolled column when most are tall (manga, webtoons, documents).
    public static func automatic(widePages: Int, of count: Int) -> PageMode {
        count > 0 && widePages * 2 > count ? .pages : .scroll
    }
}

/// How a book of pages with text is shown: the pages as they are printed, or their text set by the reader.
public enum PageLayoutMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// The pages as they are printed.
    case original
    /// The page text reflowed into the reader's typography (`PageReflowContent`).
    case adapted

    /// The mode a book is shown in: what the reader chose, Original when nothing is chosen, and always Original for
    /// a book without text (a scan without a text layer, a comic, a PDF on Apple TV).
    public static func shown(_ stored: PageLayoutMode?, hasText: Bool) -> PageLayoutMode {
        hasText ? (stored ?? .original) : .original
    }
}

/// How a page is fitted to the screen before the reader zooms.
public enum PageFit: String, Codable, Sendable, CaseIterable {
    /// The whole page on the screen.
    case page
    /// The page as wide as the screen; a tall page scrolls.
    case width
    /// The page as tall as the screen; a wide page scrolls.
    case height
}

/// Whether two pages are shown side by side.
public enum PageSpread: String, Codable, Sendable, CaseIterable {
    /// Two pages on a wide screen, one on a narrow one.
    case automatic
    /// Always one page.
    case single
    /// Always two pages.
    case double
}

/// How the reader wants the pages of a book shown. Every field is optional: nil takes the next setting down,
/// the book's over its series', the series' over the app's (see `over(_:)`). New fields only ever come in as
/// optionals, so stored settings stay readable.
public struct PageSettings: Codable, Hashable, Sendable {
    public var direction: PageDirection?
    public var fit: PageFit?
    public var spread: PageSpread?
    /// In a spread of two pages, the first page (the cover) stands alone, so the pages after it pair up as
    /// the book was printed.
    public var coverAlone: Bool?
    /// Blank margins around the printed area are cut off before the page is fitted. Nil all the way down means
    /// automatic (`cropsMargins(text:narrow:)`): cut for pages of text on a narrow screen, where their print is small,
    /// and kept everywhere else.
    public var cropMargins: Bool?
    /// The language the text on the pictures is in, as a BCP-47 code ("ja", "en"); nil for Automatic: the
    /// language the book names, else the one the text looks like.
    public var textLanguage: String?
    /// The text on the pictures is shown translated, over the original.
    public var translate: Bool?
    /// The pages are drawn in the reader theme's paper and ink ("Match theme"): white paper takes the theme's paper
    /// and black print its ink. Nil all the way down means automatic (`matchesTheme(typeset:comic:)`): on for typeset
    /// pages, off for scans. A comic is never recoloured, whatever this says.
    public var matchTheme: Bool?
    /// Pages or Scroll. Nil all the way down means automatic (`PageMode.automatic`): by the shape of most pages.
    /// Older builds do not know it; they read the vertical `direction` written beside it (`choose(mode:)`).
    public var mode: PageMode?
    /// A wide page (two printed pages in one picture) is cut down its middle and its halves are read as two pages:
    /// in one column each half fills the screen and the next half comes with a turn; in two columns the halves stand
    /// side by side either way. Off, a wide page is one whole page in one column. The reader chooses: a wide picture
    /// without a fold in its middle reads better whole.
    public var split: Bool?
    /// Original or Adapted, for this book only; nil is Original (`PageLayoutMode.shown`). Synced under a key of its own
    /// (`b.<B>.pl`), never inside `pg`: older builds write `pg` back without the fields they do not know.
    public var layout: PageLayoutMode?

    public init(direction: PageDirection? = nil, fit: PageFit? = nil, spread: PageSpread? = nil, coverAlone: Bool? = nil,
                cropMargins: Bool? = nil, textLanguage: String? = nil, translate: Bool? = nil, matchTheme: Bool? = nil,
                mode: PageMode? = nil, split: Bool? = nil, layout: PageLayoutMode? = nil) {
        self.layout = layout
        self.direction = direction
        self.fit = fit
        self.spread = spread
        self.coverAlone = coverAlone
        self.cropMargins = cropMargins
        self.textLanguage = textLanguage
        self.translate = translate
        self.matchTheme = matchTheme
        self.mode = mode
        self.split = split
    }

    /// The app's own settings, used where neither the book nor its series chose. Margins, theme colours and the mode
    /// stay open: what they mean depends on the book and the screen.
    public static let standard = PageSettings(direction: .leftToRight, fit: .page, spread: .automatic, coverAlone: true, split: true)

    /// These settings, with what they leave open taken from `other`.
    public func over(_ other: PageSettings) -> PageSettings {
        PageSettings(direction: direction ?? other.direction, fit: fit ?? other.fit, spread: spread ?? other.spread,
                     coverAlone: coverAlone ?? other.coverAlone, cropMargins: cropMargins ?? other.cropMargins,
                     textLanguage: textLanguage ?? other.textLanguage, translate: translate ?? other.translate,
                     matchTheme: matchTheme ?? other.matchTheme, mode: mode ?? other.mode, split: split ?? other.split,
                     layout: layout ?? other.layout)
    }

    /// These settings as this build reads them: the vertical direction of an older build is the Scroll mode (unless a
    /// mode is chosen beside it), with the reading direction left open.
    public var current: PageSettings {
        var read = self
        if read.direction == .vertical {
            read.direction = nil
            if read.mode == nil { read.mode = .scroll }
        }
        return read
    }

    /// Chooses the mode, nil for Automatic. Scroll is also written as the vertical direction older builds know, while
    /// no reading direction is chosen, so they show the book as a column too; Pages and Automatic take it away.
    public mutating func choose(mode new: PageMode?) {
        mode = new
        if new == .scroll {
            if direction == nil { direction = .vertical }
        } else if direction == .vertical {
            direction = nil
        }
    }

    /// Chooses the reading direction, nil for Automatic. A book that scrolls by an older build's vertical direction
    /// keeps scrolling: the mode is written out first.
    public mutating func choose(direction new: PageDirection?) {
        if direction == .vertical, mode == nil { mode = .scroll }
        direction = new ?? (mode == .scroll ? .vertical : nil)
    }

    /// Whether margins are cut: as chosen, else for pages of text (a PDF that draws with fonts, a scan with a text
    /// layer) on a narrow screen, where a printed page fitted whole leaves its letters small.
    public func cropsMargins(text: Bool, narrow: Bool) -> Bool {
        cropMargins ?? (text && narrow)
    }

    /// Whether pages are drawn in the theme's colours: never for a comic, else as chosen, else for typeset pages (a
    /// PDF that draws with fonts; never a scan).
    public func matchesTheme(typeset: Bool, comic: Bool) -> Bool {
        !comic && (matchTheme ?? typeset)
    }

    /// The widest screen, in points, that counts as narrow for cutting margins by default: any phone held upright,
    /// and a slim window beside another app on an iPad or a Mac.
    public static let narrowWidth: Double = 600

    /// True when nothing is chosen.
    public var isEmpty: Bool { self == PageSettings() }

    private enum CodingKeys: String, CodingKey {
        case direction, fit, spread, coverAlone, cropMargins, textLanguage, translate, matchTheme, mode, split, layout
    }

    /// Read field by field: a value a newer version knows and this one does not leaves that field open, never
    /// the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        direction = (try? c.decodeIfPresent(String.self, forKey: .direction)).flatMap { $0 }.flatMap(PageDirection.init(rawValue:))
        fit = (try? c.decodeIfPresent(String.self, forKey: .fit)).flatMap { $0 }.flatMap(PageFit.init(rawValue:))
        spread = (try? c.decodeIfPresent(String.self, forKey: .spread)).flatMap { $0 }.flatMap(PageSpread.init(rawValue:))
        coverAlone = (try? c.decodeIfPresent(Bool.self, forKey: .coverAlone)) ?? nil
        cropMargins = (try? c.decodeIfPresent(Bool.self, forKey: .cropMargins)) ?? nil
        textLanguage = ((try? c.decodeIfPresent(String.self, forKey: .textLanguage)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        translate = (try? c.decodeIfPresent(Bool.self, forKey: .translate)) ?? nil
        matchTheme = (try? c.decodeIfPresent(Bool.self, forKey: .matchTheme)) ?? nil
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)).flatMap { $0 }.flatMap(PageMode.init(rawValue:))
        split = (try? c.decodeIfPresent(Bool.self, forKey: .split)) ?? nil
        layout = (try? c.decodeIfPresent(String.self, forKey: .layout)).flatMap { $0 }.flatMap(PageLayoutMode.init(rawValue:))
    }
}

public extension ReadingPosition {
    /// A place in a book of fixed pages: `page` counted across all files of the book from 0, and `within`, how
    /// far down that page the top of the screen is, 0...1. Turning pages, `within` is 0, or one half for the second
    /// half of a wide page read cut in two (`PageFaces.place`). The title is the page's name, so a list of bookmarks
    /// can show it; the snippet, the first words of the page's text if it has any, finds the page again in a
    /// new edition of the file where pages moved.
    static func page(_ page: Int, within: Double = 0, title: String = "", snippet: String = "") -> ReadingPosition {
        ReadingPosition(chapter: max(page, 0), block: 0, fractionInChapter: min(max(within, 0), 1), chapterTitle: title, snippet: snippet)
    }

    /// The page of a place in a book of fixed pages.
    var page: Int { chapter }

    /// How far down its page a place in a book of fixed pages is, 0...1.
    var withinPage: Double { min(max(fractionInChapter, 0), 1) }
}
