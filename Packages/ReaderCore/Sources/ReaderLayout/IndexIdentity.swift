import CoreText
import CryptoKit
import Foundation
import ReaderCore

/// Versions of the stored line index. Both are inside the hashed layout key, so an older and a newer
/// build never open each other's files.
public enum LineIndexVersion {
    /// The file layout (`LineIndexFile`).
    public static let format: UInt16 = 1
    /// Version of the line-making algorithm; bump it on any change to `Segments`, `Typesetter`, `ChapterLines`, `LineTable` or the quantisation.
    public static let algorithm: UInt16 = 6
}

/// Canonical little-endian bytes in a fixed field order: what every digest of the index is taken over. Never
/// `Hashable` or `hashValue`, which are seeded per process.
struct CanonicalBytes {
    private(set) var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func bool(_ value: Bool) { data.append(value ? 1 : 0) }
    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func i64(_ value: Int) { withUnsafeBytes(of: Int64(value).littleEndian) { data.append(contentsOf: $0) } }
    mutating func double(_ value: Double) { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    mutating func string(_ value: String) {
        let utf8 = Array(value.utf8)
        u32(UInt32(utf8.count))
        data.append(contentsOf: utf8)
    }
    mutating func strings(_ values: [String]) {
        u32(UInt32(values.count))
        values.forEach { string($0) }
    }
    mutating func bytes(_ value: Data) { data.append(value) }
}

extension Data {
    /// Lower-case hex of the bytes.
    public var hex: String { map { String(format: "%02x", $0) }.joined() }
    /// SHA-256 of the bytes.
    var sha256: Data { Data(SHA256.hash(data: self)) }
}

/// What of the system decides how text is set, beyond the reader's own settings:
/// the OS build (CoreText, hyphenation dictionaries, language detection), Bold Text, and the order of the preferred
/// languages (the fallback cascade follows it), and the font families installed on the device, which a book that uses
/// its own fonts can name. Taken once per launch and when one of them changes.
public struct LayoutEnvironment: Sendable, Hashable {
    public var system: String
    public var boldText: Bool
    public var preferredLanguages: [String]
    /// SHA-256 of the names of the font families installed on the device (`installedFamiliesDigest`): a book set in its
    /// own fonts takes a family it names from the device when it does not carry it, so a font installed or removed
    /// can move its lines. Only in the key of a look that uses the book's fonts.
    public var installedFamilies: Data

    public init(system: String = ProcessInfo.processInfo.operatingSystemVersionString, boldText: Bool = false,
                preferredLanguages: [String] = Locale.preferredLanguages,
                installedFamilies: Data = LayoutEnvironment.installedFamiliesDigest()) {
        self.system = system
        self.boldText = boldText
        self.preferredLanguages = preferredLanguages
        self.installedFamilies = installedFamilies
    }

    /// The digest of the installed font families, in a fixed order.
    public static func installedFamiliesDigest(_ families: [String]? = nil) -> Data {
        let names = families ?? ((CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? [])
        var bytes = CanonicalBytes()
        bytes.strings(names.sorted())
        return bytes.data.sha256
    }
}

/// The layout key of a stored line table: the snapped text width, every setting that changes the
/// lines, the faces they resolve to and the system they are set by. Ink, theme, scheme, display scale, page height,
/// columns, fold, the top and bottom margins and justification are not in it: none of them moves a line break.
public struct LayoutFingerprint: Sendable, Hashable {
    /// The text width the lines were set at, whole points (`ColumnPlan` floors it, `WidthSnap` steps it).
    public let width: Int
    /// The canonical key bytes, kept in the file so a file is opened only by the key it was made for.
    public let bytes: Data
    /// SHA-256 of `bytes`.
    public let digest: Data
    /// SHA-256 of the key without the width: the widths of one look of the text are kept and dropped together.
    public let typographyDigest: Data

    /// 16 hex digits of the digest, for file names.
    public var name: String { digest.prefix(8).hex }

    public init(width: CGFloat, typography: Typography, environment: LayoutEnvironment, bookFamilies: [String] = []) {
        self.width = max(Int(width.rounded(.down)), 0)
        var look = CanonicalBytes()
        look.u16(LineIndexVersion.format)
        look.u16(LineIndexVersion.algorithm)
        let t = typography
        look.string(t.font.rawValue)
        look.i64(Int((t.size * 64).rounded()))
        look.i64(Int((t.lineHeight * 1000).rounded()))
        // Justification moves no break, top or foot (`justifyInvariance`): one table serves both.
        look.bool(t.hyphenate)
        look.bool(t.indent)
        look.bool(t.bookFonts)
        look.bool(t.bookStyles)
        look.bool(t.trim)
        look.string(t.joinLines.rawValue)
        look.string(t.language ?? "")
        look.string(environment.system)
        look.bool(environment.boldText)
        look.bytes(Data(environment.preferredLanguages.joined(separator: ",").utf8).sha256)
        // Every face the reader's font resolves to, by name and version: New York and San Francisco follow Bold Text and
        // the OS with no change of their name.
        for (bold, italic) in [(false, false), (true, false), (false, true), (true, true)] {
            let face = t.font.font(size: t.size, bold: bold, italic: italic)
            look.string(CTFontCopyPostScriptName(face) as String)
            look.string((CTFontCopyName(face, kCTFontVersionNameKey) as String?) ?? "")
        }
        look.strings(t.bookFonts ? bookFamilies.sorted() : [])
        // The book's own fonts take a family the book names from the device when the book does not carry it.
        if t.bookFonts { look.bytes(environment.installedFamilies) }
        typographyDigest = look.data.sha256
        var key = look
        key.u16(UInt16(clamping: self.width))
        bytes = key.data
        digest = key.data.sha256
    }

    /// The key as it is read back from a file's header.
    init(width: Int, bytes: Data, typographyDigest: Data) {
        self.width = width
        self.bytes = bytes
        self.digest = bytes.sha256
        self.typographyDigest = typographyDigest
    }
}

/// The fingerprint of a chapter's text as it is set: SHA-256/128 of its blocks
/// after the replacement rules, in canonical bytes. A stored table is used only for blocks with the same hash, so a
/// rule changed here or by sync, or a changed file, makes only the chapters it touched miss.
public enum ChapterHash {
    public static func of(_ blocks: [Block]) -> Data {
        var hasher = SHA256()
        var out = CanonicalBytes()
        func flush() {
            hasher.update(data: out.data)
            out = CanonicalBytes()
        }
        out.u32(UInt32(blocks.count))
        for block in blocks {
            switch block {
            case .heading(let runs, let level, let style):
                out.u8(1)
                put(runs, &out)
                out.i64(level)
                put(style, &out)
            case .paragraph(let runs, let style):
                out.u8(2)
                put(runs, &out)
                put(style, &out)
            case .image(let picture):
                out.u8(3)
                out.string(picture.path)
                out.string(picture.alt)
                out.bool(picture.size != nil)
                out.double(Double(picture.size?.width ?? 0))
                out.double(Double(picture.size?.height ?? 0))
                out.bool(picture.inline)
                out.u8(picture.tone.rawValue)
                out.u8(picture.role.rawValue)
            case .separator:
                out.u8(4)
            case .blank:
                out.u8(5)
            }
            if out.data.count > 1 << 16 { flush() }
        }
        flush()
        return Data(hasher.finalize()).prefix(16)
    }

    private static func put(_ style: BlockStyle, _ out: inout CanonicalBytes) {
        guard style != .plain else { return out.u8(0) }
        out.u8(1)
        out.string(style.align.map { "\($0)" } ?? "")
        put(style.indent, &out)
        out.double(style.left.em)
        out.double(style.left.part)
        out.double(style.right.em)
        out.double(style.right.part)
        put(style.top, &out)
        put(style.bottom, &out)
        out.double(style.scale)
        out.strings(style.family)
        out.bool(style.hardLine)
        out.i64(style.listLevel)
        out.bool(style.continues)
        out.bool(style.verse)
        out.u8(style.direction.map { $0.rawValue + 1 } ?? 0)
        out.bool(style.flowsOn)
        out.string(style.language ?? "")
        switch style.role {
        case nil: out.u8(0)
        case .quote(let depth): out.u8(1); out.i64(depth)
        case .code(let group, let language): out.u8(2); out.i64(group); out.string(language ?? "")
        case .caption: out.u8(3)
        case .noteBody(let id): out.u8(4); out.string(id)
        case .titlePage: out.u8(5)
        case .signature: out.u8(6)
        }
        if let cell = style.table {
            out.u8(1)
            for value in [cell.table, cell.row, cell.column, cell.rowSpan, cell.columnSpan] { out.i64(value) }
            out.bool(cell.header)
            out.string(cell.align.map { "\($0)" } ?? "")
        } else {
            out.u8(0)
        }
        out.strings(style.anchors)
    }

    private static func put(_ runs: [TextRun], _ out: inout CanonicalBytes) {
        out.u32(UInt32(runs.count))
        for run in runs {
            out.string(run.text)
            out.bool(run.bold)
            out.bool(run.italic)
            out.bool(run.underline)
            out.double(run.scale)
            out.strings(run.family)
            out.i64(run.raised)
            // The structure a run carries: one set of flags, then only the fields that are there (most runs have none).
            var flags: UInt16 = 0
            if run.strike { flags |= 1 }
            if run.smallCaps { flags |= 1 << 1 }
            if run.code { flags |= 1 << 2 }
            if run.role != nil { flags |= 1 << 3 }
            if run.direction != nil { flags |= 1 << 4 }
            if run.link != nil { flags |= 1 << 5 }
            if run.language != nil { flags |= 1 << 6 }
            if run.ruby != nil { flags |= 1 << 7 }
            if run.anchor != nil { flags |= 1 << 8 }
            out.u8(UInt8(flags & 0xFF))
            out.u8(UInt8(flags >> 8))
            guard flags > 0b111 else { continue }
            if let role = run.role { out.u8(role.rawValue) }
            if let direction = run.direction { out.u8(direction.rawValue) }
            switch run.link {
            case nil: break
            case .external(let address): out.u8(1); out.string(address)
            case .inside(let path, let fragment): out.u8(2); out.string(path); out.bool(fragment != nil); out.string(fragment ?? "")
            case .note(let id): out.u8(3); out.string(id)
            }
            if let language = run.language { out.string(language) }
            if let ruby = run.ruby { out.string(ruby) }
            if let anchor = run.anchor { out.string(anchor) }
        }
    }

    private static func put(_ value: Double?, _ out: inout CanonicalBytes) {
        out.bool(value != nil)
        out.double(value ?? 0)
    }
}

/// The identity of a book's bytes: SHA-256 of each file and how it is opened, never on the open path.
public enum ContentDigest {
    /// SHA-256 of a file's bytes, read in 1 MB pieces.
    public static func file(at url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty {
            hasher.update(data: piece)
        }
        return Data(hasher.finalize())
    }

    /// The digest of a book made of files: each file's digest with the options it is opened with (encoding, how its
    /// chapters are cut, chapters hidden because a neighbouring file has them), in reading order.
    public static func book(_ files: [(digest: Data, options: String)]) -> Data {
        var out = CanonicalBytes()
        out.u32(UInt32(files.count))
        for file in files {
            out.bytes(file.digest)
            out.string(file.options)
        }
        return out.data.sha256
    }
}
