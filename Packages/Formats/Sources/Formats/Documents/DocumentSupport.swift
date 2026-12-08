import Compression
import Foundation
import ReaderCore

/// Pieces the single-file document readers (DOCX, ODT, RTF, HTML, MHTML, Markdown, UMD) share.
enum DocumentSupport {
    /// A whole document read into blocks, cut into chapters the same way for every one of these formats.
    /// Large multi-chapter documents pack their chapters via `PackedChapters` so unread chapters stay mapped out of heap memory.
    struct Parts: Sendable {
        static let packChapterThreshold = 8
        static let packWeightThreshold = 64 << 10

        private enum Storage: Sendable {
            case inline([[Block]])
            case packed(PackedChapters)
        }

        var chapters: [ChapterInfo]
        private let storage: Storage

        init(chapters: [ChapterInfo], bodies: [[Block]]) {
            self.chapters = chapters
            let totalWeight = chapters.reduce(0) { $0 + $1.weight }
            if bodies.count >= Self.packChapterThreshold || totalWeight >= Self.packWeightThreshold {
                self.storage = .packed(PackedChapters.pack(bodies))
            } else {
                self.storage = .inline(bodies)
            }
        }

        var isPacked: Bool {
            if case .packed = storage { return true }
            return false
        }

        func blocks(_ index: Int) throws -> [Block] {
            switch storage {
            case .inline(let bodies):
                return bodies.indices.contains(index) ? bodies[index] : []
            case .packed(let packed):
                return try packed.blocks(index)
            }
        }
    }

    /// Cuts the blocks of a whole document into chapters by `options.split`. Left out, the document is cut at
    /// its headings when it has at least two of a kind, else into even parts; a short document without
    /// headings stays one chapter named after the book. These formats have no chapters of their own, so
    /// `.original` is read as automatic. `title` names the text before the first heading.
    static func parts(of blocks: [Block], title: String, options: OpenOptions) throws -> Parts {
        var rule = options.split ?? .automatic
        if rule == .original { rule = .automatic }
        let cleaned = droppingDeadLinks(blocks).withoutStrayBlanks(nearHeadings: false)
        var found = AutoContents.split(cleaned, rule: rule, joinsHeadingLines: options.joinsHeadingLines ?? false,
                                       byLanguage: options.headingsByLanguage)
        if found.isEmpty {
            // A document with nothing to read still opens, as one empty chapter.
            return Parts(chapters: [ChapterInfo(index: 0, title: title, automatic: true, madeUpTitle: true)], bodies: [[]])
        }
        if found.count == 1, found[0].title.isEmpty {
            found[0].title = title
            return Parts(chapters: [ChapterInfo(index: 0, title: title, automatic: false, madeUpTitle: true,
                                                weight: AutoChapters.length(of: found[0].blocks))],
                         bodies: [found[0].blocks])
        }
        var counter = 0
        let named = AutoChapters.named(found, lead: title, counter: &counter)
        let even = found.allSatisfy { $0.title.isEmpty }
        return Parts(chapters: named.enumerated().map {
            ChapterInfo(index: $0.offset, title: $0.element.title, automatic: even, madeUpTitle: $0.element.madeUp,
                        weight: AutoChapters.length(of: $0.element.blocks))
        }, bodies: named.map(\.blocks))
    }

    /// A document of one file with the links that lead nowhere in it made plain text: an inside link whose anchor no
    /// block or run of the document carries (or that names only a file, which such a document has no chapter for), and
    /// a note mark whose note the document does not hold. A converted file often keeps links to ids it lost; drawn as
    /// links they would do nothing on a tap. The text, and so every place, stays as it is.
    static func droppingDeadLinks(_ blocks: [Block]) -> [Block] {
        func dead(_ link: Link?, _ anchors: Set<String>) -> Bool {
            switch link {
            case .inside(_, let fragment)?: fragment.map { !anchors.contains($0) } ?? true
            case .note(let id)?: BookReference.split(id).fragment.map { !anchors.contains($0) } ?? true
            case .external?, nil: false
            }
        }
        guard hasInsideLinks(blocks) else { return blocks }
        var anchors: Set<String> = []
        for block in blocks {
            if let style = block.style {
                anchors.formUnion(style.anchors)
                if case .noteBody(let id)? = style.role { anchors.insert(id) }
            }
            for run in block.runs { if let anchor = run.anchor { anchors.insert(anchor) } }
        }
        return blocks.map { block in
            guard block.runs.contains(where: { dead($0.link, anchors) }) else { return block }
            let runs = block.runs.map { run in
                guard dead(run.link, anchors) else { return run }
                var plain = run
                plain.link = nil
                return plain
            }
            switch block {
            case .heading(_, let level, let style): return .heading(runs, level: level, style: style)
            case .paragraph(_, let style): return .paragraph(runs, style: style)
            case .image, .separator, .blank: return block
            }
        }
    }

    /// Whether a run of the blocks links inside the book or to a note: only then can a link lead nowhere.
    static func hasInsideLinks(_ blocks: [Block]) -> Bool {
        blocks.contains { $0.runs.contains { if case .external? = $0.link { false } else { $0.link != nil } } }
    }

    /// Footnotes and endnotes go after the text, under a heading of the level the document's chapters have,
    /// so they become a chapter of their own when the document is cut at its headings.
    static func appendingNotes(_ notes: [Block], to blocks: [Block]) -> [Block] {
        guard notes.contains(where: { !$0.plainText.isEmpty }) else { return blocks }
        var counts: [Int: Int] = [:]
        for block in blocks {
            if case .heading(let runs, let level, _) = block, level <= 3, !runs.plainText.isEmpty { counts[level, default: 0] += 1 }
        }
        let level = counts.filter { $0.value >= 2 }.keys.min() ?? 2
        var title = TextRun("Notes")
        title.role = .generated
        return blocks + [.heading([title], level: level)] + notes
    }

    /// Marks every paragraph and heading of a note's blocks as the body of note `id`, so `BookContent.note(_:)` finds
    /// them.
    static func markingNote(_ blocks: [Block], id: String) -> [Block] {
        blocks.map { block in
            switch block {
            case .paragraph(let runs, var style):
                style.role = .noteBody(id: id)
                return .paragraph(runs, style: style)
            case .heading(let runs, let level, var style):
                style.role = .noteBody(id: id)
                return .heading(runs, level: level, style: style)
            case .image, .separator, .blank:
                return block
            }
        }
    }

    /// The block with `anchors` put before its own, which are then used up; a picture or a blank line leaves them
    /// for the next block.
    static func anchoring(_ block: Block, _ anchors: inout [String]) -> Block {
        guard !anchors.isEmpty else { return block }
        switch block {
        case .paragraph(let runs, var style):
            style.anchors = anchors + style.anchors
            anchors = []
            return .paragraph(runs, style: style)
        case .heading(let runs, let level, var style):
            style.anchors = anchors + style.anchors
            anchors = []
            return .heading(runs, level: level, style: style)
        case .image, .separator, .blank:
            return block
        }
    }

    /// A run of `text` the reader made up, tagged with `role`: list numbers, the mark between table cells.
    static func run(_ text: String, role: RunRole, like look: TextRun = TextRun("")) -> TextRun {
        var run = look
        run.text = text
        run.role = role
        return run
    }

    /// `tag` when it names another language than `around`, the language of the text around it; nil when both name
    /// the same one, however closely ("en" in "en-US" text, or the other way round).
    static func language(_ tag: String?, around: String?) -> String? {
        guard let tag, !tag.isEmpty else { return nil }
        guard let around, !around.isEmpty else { return tag }
        // Asked for every run, and most runs have the document's own tag: the same text needs no further look.
        if tag == around { return nil }
        func plain(_ tag: String) -> String {
            let small = tag.lowercased()
            return small.contains("_") ? small.replacingOccurrences(of: "_", with: "-") : small
        }
        let a = plain(tag), b = plain(around)
        if a == b || a.hasPrefix(b + "-") || b.hasPrefix(a + "-") { return nil }
        return tag
    }

    /// Where a link written in a document goes: "#name" inside the book, an address with a scheme (http, mailto)
    /// outside it, "file#name" to the name in whichever part has it. Nil for an empty link.
    static func link(_ reference: String) -> Link? {
        let href = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty else { return nil }
        if href.first == "#" {
            let fragment = String(href.dropFirst())
            return fragment.isEmpty ? nil : .inside(path: "", fragment: fragment)
        }
        if href.firstMatch(of: /^[A-Za-z][A-Za-z0-9+.\-]*:/) != nil { return .external(href) }
        guard let hash = href.firstIndex(of: "#") else { return .inside(path: href, fragment: nil) }
        let fragment = String(href[href.index(after: hash)...])
        return .inside(path: String(href[..<hash]), fragment: fragment.isEmpty ? nil : fragment)
    }

    /// "Author - Title" is a common way to name a file; any other name is only the title.
    static func titleAndAuthor(fromFileName name: String) -> (title: String, author: String) {
        guard let dash = name.range(of: " - ") else { return (name, "") }
        let author = name[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
        let title = name[dash.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !author.isEmpty, !title.isEmpty else { return (name, "") }
        return (title, author)
    }

    /// Metadata for a document: its own title and author when it has them, else what the file name says.
    static func metadata(title: String?, author: String?, language: String?, cover: Data?, fileName: String,
                         identifiers: [String] = []) -> BookMetadata {
        let ownTitle = title.map(TextTidy.text) ?? ""
        let ownAuthor = author.map(TextTidy.text) ?? ""
        let named = titleAndAuthor(fromFileName: fileName)
        let lang = language.map(TextTidy.text)
        return BookMetadata(title: ownTitle.isEmpty ? named.title : ownTitle,
                            author: ownAuthor.isEmpty ? (ownTitle.isEmpty ? named.author : "") : ownAuthor,
                            language: lang?.isEmpty == false ? lang : nil,
                            cover: cover,
                            identifiers: BookIdentifier.normalised(identifiers),
                            titleFromFile: ownTitle.isEmpty && named.author.isEmpty)
    }

    // MARK: Lists

    /// A list number as a document asks for it: "decimal", "lowerLetter", "upperRoman" and the like (Word),
    /// or "1", "a", "A", "i", "I" (OpenDocument).
    static func listNumber(_ value: Int, format: String) -> String {
        switch format {
        case "lowerLetter", "a": letters(value, upper: false)
        case "upperLetter", "A": letters(value, upper: true)
        case "lowerRoman", "i": roman(value).lowercased()
        case "upperRoman", "I": roman(value)
        case "decimalZero": value < 10 ? "0\(value)" : "\(value)"
        case "none", "": ""
        default: "\(value)"
        }
    }

    static func letters(_ value: Int, upper: Bool) -> String {
        FormatSupport.letters(value, upper: upper)
    }

    static func roman(_ value: Int) -> String {
        FormatSupport.roman(value)
    }

    /// A bullet as Word and Writer store it, often a private-use character of the Symbol or Wingdings font,
    /// made a character every font has.
    static func bullet(_ text: String) -> String {
        guard let scalar = text.unicodeScalars.first else { return "\u{2022}" }
        switch scalar.value {
        case 0xF0B7, 0xB7, 0xF06C, 0xF09F: return "\u{2022}"
        case 0xF0A7, 0xF06E: return "\u{25AA}"
        case 0xF0D8: return "\u{27A2}"
        case 0xF0FC: return "\u{2713}"
        case 0xF076: return "\u{2756}"
        case 0x6F where text == "o": return "\u{25E6}"
        case 0xE000...0xF8FF: return "\u{2022}"
        default: return text
        }
    }

    // MARK: Text encodings

    /// The encoding an IANA charset name stands for, as a web browser reads it: "iso-8859-1" and "ascii" are
    /// Windows-1252, "gb2312" and "gbk" are GB 18030, which holds both.
    static func encoding(named raw: String) -> String.Encoding? {
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"';")).lowercased()
        guard !name.isEmpty else { return nil }
        switch name {
        case "utf-8", "utf8", "unicode-1-1-utf-8": return .utf8
        case "utf-16", "utf-16le", "unicode": return .utf16LittleEndian
        case "utf-16be": return .utf16BigEndian
        case "iso-8859-1", "latin1", "us-ascii", "ascii", "iso8859-1", "l1": return .windowsCP1252
        case "gb2312", "gbk", "x-gbk", "gb_2312-80", "cp936", "euc-cn":
            return foundation(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        case "cp1251", "win-1251", "x-cp1251": return .windowsCP1251
        default: break
        }
        let found = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard found != kCFStringEncodingInvalidId else { return nil }
        return foundation(found)
    }

    /// The encoding of a Windows code page number such as 1251, as RTF names them.
    static func encoding(codePage: Int) -> String.Encoding? {
        switch codePage {
        case 65001: return .utf8
        case 1200: return .utf16LittleEndian
        case 936, 54936: return foundation(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        default: break
        }
        let found = CFStringConvertWindowsCodepageToEncoding(UInt32(codePage))
        guard found != kCFStringEncodingInvalidId else { return nil }
        return foundation(found)
    }

    static func foundation(_ encoding: CFStringEncoding) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }

    nonisolated(unsafe) private static let metaCharsetPattern = /<meta[^>]*?charset\s*=\s*["']?\s*([a-z0-9_:.\-]+)/
    nonisolated(unsafe) private static let xmlEncodingPattern = /<\?xml[^>]*?encoding\s*=\s*["']([a-z0-9_:.\-]+)/

    /// Reads the bytes of a web page: the reader's choice, a byte-order mark, the charset the page or its
    /// container declares, UTF-8 when the bytes are valid UTF-8, else the most likely single-byte encoding.
    static func decodeHTML(_ data: Data, declared: String? = nil, chosen: TextEncoding? = nil) -> String {
        if let chosen, let text = chosen.decode(data) { return text }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFF, 0xFE]), let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) { return text }
        if data.starts(with: [0xFE, 0xFF]), let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) { return text }
        if data.count >= 4, data.count % 2 == 0 {
            let s = data.startIndex
            let b0 = data[s], b1 = data[s + 1], b2 = data[s + 2], b3 = data[s + 3]
            if b0 != 0, b1 == 0, b2 != 0, b3 == 0, let text = String(data: data, encoding: .utf16LittleEndian) {
                return text
            }
            if b0 == 0, b1 != 0, b2 == 0, b3 != 0, let text = String(data: data, encoding: .utf16BigEndian) {
                return text
            }
        }
        let asked = declared.flatMap(encoding(named:)) ?? sniffCharset(data).flatMap(encoding(named:))
        // A page cannot really be in UTF-16 when it declares so in ASCII bytes; that is a copied header.
        if let asked, asked != .utf16LittleEndian, asked != .utf16BigEndian, asked != .utf16,
           let text = String(data: data, encoding: asked) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let guessed = try? TXTBook.decode(data) { return guessed.text }
        return String(decoding: data, as: UTF8.self)
    }

    /// The charset a page names in its first bytes: `<meta charset>`, a `Content-Type` meta, or the XML
    /// declaration.
    static func sniffCharset(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(4096).map { $0 < 0x80 ? $0 : 0x20 }, as: UTF8.self).lowercased()
        if let match = head.firstMatch(of: metaCharsetPattern) { return String(match.1) }
        if let match = head.firstMatch(of: xmlEncodingPattern) { return String(match.1) }
        return nil
    }

    // MARK: Decompression

    /// Inflates raw deflate data, or zlib data when `zlib` is true (a two-byte header and a checksum at the
    /// end around the same stream). `expected` is the size when it is known exactly. Nil when the stream is
    /// damaged or exceeds `limit`.
    static func inflate(_ data: Data, zlib: Bool, expected: Int? = nil,
                        limit: Int = FormatSupport.maxEntryBytes) -> Data? {
        guard limit >= 0 else { return nil }
        if let expected {
            guard expected >= 0, expected <= limit else { return nil }
            if expected == 0 { return Data() }
        }
        var body = data
        if zlib {
            guard data.count >= 2 else { return nil }
            let first = data[data.startIndex], second = data[data.startIndex + 1]
            if first & 0x0F == 8, (UInt16(first) << 8 | UInt16(second)) % 31 == 0 {
                // A preset dictionary is never used by these files.
                guard second & 0x20 == 0 else { return nil }
                body = data.dropFirst(2)
            }
        }
        if body.isEmpty { return Data() }
        if let expected, expected > 0 {
            let (scaled, overflow) = body.count.multipliedReportingOverflow(by: 32)
            let directLimit = overflow ? limit : max(scaled, 8 << 20)
            if expected <= directLimit {
                var output = Data(count: expected)
                let written = output.withUnsafeMutableBytes { destination in
                    body.withUnsafeBytes { source in
                        compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, expected,
                                                  source.bindMemory(to: UInt8.self).baseAddress!, body.count, nil, COMPRESSION_ZLIB)
                    }
                }
                if written == expected { return output }
                if written > 0 { return output.prefix(written) }
            }
            return inflateStream(body, limit: min(expected, limit))
        }
        return inflateStream(body, limit: limit)
    }

    private static func inflateStream(_ body: Data, limit: Int) -> Data? {
        let chunk = 64 << 10
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }
        var output = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        let ok: Bool = body.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = raw.count
            while true {
                let beforeSrc = stream.pointee.src_size
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.pointee.dst_size
                if produced > 0 {
                    output.append(buffer, count: produced)
                    if output.count > limit { return false }
                }
                switch status {
                case COMPRESSION_STATUS_END: return true
                case COMPRESSION_STATUS_OK:
                    // Input used up without an end: a cut stream; what came out is kept.
                    if stream.pointee.src_size == 0, stream.pointee.dst_size > 0 { return !output.isEmpty }
                    if produced == 0, stream.pointee.src_size == beforeSrc { return false }
                default: return !output.isEmpty
                }
            }
        }
        return ok ? output : nil
    }

    // MARK: Markup

    /// Escapes text for an XML document, dropping characters XML does not allow.
    static func escapeXML(_ text: some StringProtocol, attribute: Bool = false) -> String {
        var result = ""
        result.unicodeScalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"" where attribute: result += "&quot;"
            default:
                if isXMLCharacter(scalar.value) { result.unicodeScalars.append(scalar) }
            }
        }
        return result
    }

    static func isXMLCharacter(_ value: UInt32) -> Bool {
        switch value {
        case 0x9, 0xA, 0xD: true
        case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
    }

    /// Decodes a `data:` URL: its media type and bytes.
    static func dataURL(_ text: String) -> (type: String, data: Data)? {
        guard text.count > 5, text.prefix(5).lowercased() == "data:", let comma = text.firstIndex(of: ",") else { return nil }
        let header = text[text.index(text.startIndex, offsetBy: 5)..<comma].lowercased()
        let payload = text[text.index(after: comma)...]
        let type = header.split(separator: ";").first.map(String.init) ?? "text/plain"
        if header.hasSuffix(";base64") {
            let clean = payload.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: String(clean), options: .ignoreUnknownCharacters) else { return nil }
            return (type, data)
        }
        guard let decoded = String(payload).removingPercentEncoding else { return nil }
        return (type, Data(decoded.utf8))
    }

    /// Resolves a reference written in a file at `folder` (a path inside a package, "" for the top) to a path
    /// inside the same package: "../media/a.png" from "word" is "media/a.png". Nil for a reference that
    /// leaves the package or names another place.
    static func join(_ folder: String, _ reference: String) -> String? {
        FormatSupport.joinPath(folder, reference, clamped: false)
    }
}

extension DocumentSupport {
    /// Images a web page carries as `data:` URLs, kept under made-up paths so blocks stay small.
    final class InlineImages: @unchecked Sendable {
        private(set) var images: [String: Data] = [:]
        private var known: [String: String] = [:]

        /// The path an inline image is kept under, or nil when `reference` is not a `data:` URL.
        func path(for reference: String) -> String? {
            guard reference.prefix(5).lowercased() == "data:" else { return nil }
            if let path = known[reference] { return path }
            guard let decoded = DocumentSupport.dataURL(reference), decoded.type.hasPrefix("image/") else { return nil }
            let path = "inline/\(images.count + 1)"
            images[path] = decoded.data
            known[reference] = path
            return path
        }
    }
}
