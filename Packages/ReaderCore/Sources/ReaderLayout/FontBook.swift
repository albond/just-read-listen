import CoreText
import Foundation
import ReaderCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
public typealias PlatformFont = NSFont
#else
public typealias PlatformFont = UIFont
#endif

/// The faces the reader offers for the text of a book. All of them ship with the system.
public enum ReaderFont: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case newYork, georgia, palatino, charter, timesNewRoman
    case sanFrancisco, avenirNext, helveticaNeue

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .newYork: "New York"
        case .georgia: "Georgia"
        case .palatino: "Palatino"
        case .charter: "Charter"
        case .timesNewRoman: "Times New Roman"
        case .sanFrancisco: "San Francisco"
        case .avenirNext: "Avenir Next"
        case .helveticaNeue: "Helvetica Neue"
        }
    }

    public var isSerif: Bool {
        switch self {
        case .newYork, .georgia, .palatino, .charter, .timesNewRoman: true
        case .sanFrancisco, .avenirNext, .helveticaNeue: false
        }
    }

    /// Family name of an installed face; nil for the two system designs.
    private var family: String? {
        switch self {
        case .newYork, .sanFrancisco: nil
        default: label
        }
    }

    /// The face at a size, in its real bold and italic where it has them.
    public func font(size: CGFloat, bold: Bool = false, italic: Bool = false) -> CTFont {
        FontBook.styled(base(size: size, bold: bold, italic: italic), bold: bold, italic: italic).font
    }

    public func platformFont(size: CGFloat, bold: Bool = false, italic: Bool = false) -> PlatformFont {
        font(size: size, bold: bold, italic: italic) as PlatformFont
    }

    /// The face before bold and italic are looked for. The system designs come with them already.
    fileprivate func base(size: CGFloat, bold: Bool, italic: Bool) -> CTFont {
        if let family { return FontBook.installed(family, size: size) ?? ReaderFont.newYork.base(size: size, bold: bold, italic: italic) }
        var descriptor = PlatformFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular).fontDescriptor
        if self == .newYork { descriptor = descriptor.withDesign(.serif) ?? descriptor }
        #if os(macOS)
        if italic { descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.italic)) }
        return (NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size)) as CTFont
        #else
        if italic { descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) ?? descriptor }
        return UIFont(descriptor: descriptor, size: size) as CTFont
        #endif
    }

    /// True when the face is on this device and has both Latin and Cyrillic letters.
    public var exists: Bool {
        guard let family else { return true }
        guard let font = FontBook.installed(family, size: 16) else { return false }
        let covered = CTFontCopyCharacterSet(font) as CharacterSet
        return "AaЖжЇїҐґ".unicodeScalars.allSatisfy(covered.contains)
    }

    /// The faces to offer on this device.
    public static let available: [ReaderFont] = allCases.filter(\.exists)

    /// This face if the device has it, the system serif otherwise.
    public var usable: ReaderFont { Self.available.contains(self) ? self : .newYork }
}

/// Finds the font for a piece of text: the reader's face, a font the book carries, or an installed one the
/// book names. Fonts from the book are loaded for drawing only and never registered with the system.
public final class FontBook: @unchecked Sendable {
    /// A font ready to set text in. `fakeBold` asks for a thickened outline when the face has no bold of its own.
    public struct Face: @unchecked Sendable {
        public let font: CTFont
        public var fakeBold = false

        public init(font: CTFont, fakeBold: Bool = false) {
            self.font = font
            self.fakeBold = fakeBold
        }
    }

    private struct Key: Hashable {
        var reader: ReaderFont
        var bookFonts: Bool
        var families: [String]
        var bold: Bool
        var italic: Bool
        var size: CGFloat
    }

    private let content: (any BookContent)?
    private let lock = NSLock()
    private var listed: [BookFont]?
    private var files: [String: CGFont?] = [:]
    private var faces: [Key: Face] = [:]

    /// Names the book for the caches shared between books, such as the decoded pictures: the same book opened
    /// again finds what it left there.
    public let scope: String

    public init(content: (any BookContent)? = nil, scope: String = UUID().uuidString) {
        self.content = content
        self.scope = scope
    }

    private var keptLines: ParagraphLineCache?

    /// Starts keeping the lines of the paragraphs set from here on in this book (`ParagraphLineCache`), and gives the
    /// cache; asked again, gives the same one.
    @discardableResult
    public func keepParagraphLines() -> ParagraphLineCache {
        lock.withLock {
            if let kept = keptLines { return kept }
            let made = ParagraphLineCache()
            keptLines = made
            return made
        }
    }

    /// Stops keeping paragraph lines: chapters set from here on keep none. Text set already holds the cache as long
    /// as it lives.
    public func stopKeepingParagraphLines() {
        lock.withLock { keptLines = nil }
    }

    /// The cache of paragraph lines of this book, nil until something asks to keep them.
    public var paragraphLines: ParagraphLineCache? { lock.withLock { keptLines } }

    /// A picture or other file of the book.
    public func resource(at path: String) -> Data? { content?.resource(at: path) }

    /// The font for text that asks for `families` (most wanted first; empty when the book says nothing).
    /// Text that is monospaced by nature stays so whatever the switches say.
    public func face(families: [String] = [], bold: Bool = false, italic: Bool = false, size: CGFloat, typography: Typography) -> Face {
        let key = Key(reader: typography.font, bookFonts: typography.bookFonts, families: families, bold: bold, italic: italic, size: size)
        lock.lock()
        defer { lock.unlock() }
        if let known = faces[key] { return known }
        let made = resolve(key)
        if faces.count > 600 { faces.removeAll(keepingCapacity: true) }
        faces[key] = made
        return made
    }

    private func resolve(_ key: Key) -> Face {
        let names = key.families.map { $0.lowercased() }
        let reader = { Self.styled(key.reader.base(size: key.size, bold: key.bold, italic: key.italic), bold: key.bold, italic: key.italic) }
        let system = { (font: ReaderFont) in Self.styled(font.base(size: key.size, bold: key.bold, italic: key.italic), bold: key.bold, italic: key.italic) }
        let monospaced = { Self.styled(PlatformFont.monospacedSystemFont(ofSize: key.size, weight: .regular) as CTFont, bold: key.bold, italic: key.italic) }
        if names == ["monospace"] { return monospaced() }
        guard key.bookFonts else { return Paginator.isMonospace(names) ? monospaced() : reader() }
        for (name, lower) in zip(key.families, names) {
            if let carried = carried(lower, bold: key.bold, italic: key.italic, size: key.size) { return carried }
            switch lower {
            case "serif": return system(.newYork)
            case "sans-serif": return system(.sanFrancisco)
            case "monospace": return monospaced()
            case "cursive", "fantasy", "inherit", "": continue
            default:
                if let installed = Self.installed(name, size: key.size) { return Self.styled(installed, bold: key.bold, italic: key.italic) }
            }
        }
        return reader()
    }

    /// A font file from the book for a family, in the closest weight and slant it has.
    private func carried(_ family: String, bold: Bool, italic: Bool, size: CGFloat) -> Face? {
        if listed == nil { listed = content?.fonts ?? [] }
        let candidates = (listed ?? []).filter { $0.family.lowercased() == family }
            .sorted { distance($0, bold, italic) < distance($1, bold, italic) }
        for candidate in candidates {
            guard let graphics = file(candidate.path) else { continue }
            var font = CTFontCreateWithGraphicsFont(graphics, size, nil, nil)
            if italic, !candidate.italic { font = Self.slanted(font) }
            return Face(font: font, fakeBold: bold && !candidate.bold)
        }
        return nil
    }

    private func distance(_ font: BookFont, _ bold: Bool, _ italic: Bool) -> Int {
        // A missing slant is easier to make up than a wrong one is to undo.
        (font.italic == italic ? 0 : (font.italic ? 4 : 2)) + (font.bold == bold ? 0 : (font.bold ? 3 : 1))
    }

    /// Reads a font file once; a file that is not a usable font is remembered as such.
    private func file(_ path: String) -> CGFont? {
        if let known = files[path] { return known }
        var loaded: CGFont?
        if var data = content?.resource(at: path), !data.isEmpty {
            if WOFF.isWOFF(data) {
                data = WOFF.sfnt(from: data) ?? Data()
            } else if WOFF.isWOFF2(data) {
                data = Data()
            }
            if !data.isEmpty, let provider = CGDataProvider(data: data as CFData) { loaded = CGFont(provider) }
        }
        files[path] = .some(loaded)
        return loaded
    }

    // MARK: Installed fonts

    /// An installed family by name, or nil when the device has none: Core Text would otherwise hand back a
    /// substitute without saying so.
    public static func installed(_ family: String, size: CGFloat) -> CTFont? {
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        guard let match = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, Set([kCTFontFamilyNameAttribute as String]) as CFSet) else { return nil }
        let font = CTFontCreateWithFontDescriptor(match, size, nil)
        return (CTFontCopyFamilyName(font) as String).caseInsensitiveCompare(family) == .orderedSame ? font : nil
    }

    /// Gives a font the bold and italic asked for: the family's own where it has them, made up otherwise.
    public static func styled(_ base: CTFont, bold: Bool, italic: Bool) -> Face {
        let has = CTFontGetSymbolicTraits(base)
        var font = base
        var needBold = bold && !has.contains(.traitBold) && !heavy(base)
        var needItalic = italic && !has.contains(.traitItalic)
        guard needBold || needItalic else { return Face(font: base) }
        var wanted: CTFontSymbolicTraits = []
        if needBold { wanted.insert(.traitBold) }
        if needItalic { wanted.insert(.traitItalic) }
        if let both = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, wanted, wanted) {
            return Face(font: both)
        }
        if needBold, let heavier = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitBold, .traitBold) {
            font = heavier
            needBold = false
        }
        if needItalic, let leaning = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitItalic, .traitItalic) {
            font = leaning
            needItalic = false
        }
        if needItalic { font = slanted(font) }
        return Face(font: font, fakeBold: needBold)
    }

    /// True for a font already heavier than regular, such as the system's semibold.
    private static func heavy(_ font: CTFont) -> Bool {
        let traits = CTFontCopyTraits(font) as? [CFString: Any]
        return ((traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0) > 0.2
    }

    /// An upright font leaned over, for faces that have no italic.
    private static func slanted(_ font: CTFont) -> CTFont {
        var lean = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
        return CTFontCreateCopyWithAttributes(font, 0, &lean, nil)
    }
}
