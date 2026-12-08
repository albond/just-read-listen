import Foundation
import ReaderCore
import Synchronization

/// A plain text file. Chapters are found by their headings; a text without headings is cut into even parts,
/// so every book has a table of contents.
public struct TXTBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    /// The encoding the text was found to be in; `nil` when the reader chose one or it is not one of ours.
    public let detectedEncoding: TextEncoding?
    private let storage: Storage

    /// Where the chapters' text is.
    enum Storage: Sendable {
        /// The text in UTF-8 (the file itself when it is in UTF-8, from `offset`; else a copy) and where each chapter
        /// is in it: a chapter is cut into blocks again when it is asked for, so only its own text is ever held.
        case text(Data, offset: Int, TextIndex)
        /// Blocks made at once: only when the text could not be cut a chapter at a time the same way.
        case blocks([[Block]])
    }

    /// Opens the file mapped. Where the chapters are is worked out once and kept in the caches by the file's contents
    /// and `options`, so opening the book again reads neither its whole text nor its encoding again.
    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let name = context.stem(of: url)
        let key = ChapterIndexCache.disabled ? nil : ChapterIndexCache.key(data, kind: "txt", options: options, extra: name)
        if let key, let book = Self.cached(key: key, data: data, fileName: name) {
            self = book
            return
        }
        try self.init(data: data, fileName: name, options: options, cacheKey: key)
    }

    /// `options.encoding` reads the text in that encoding instead of guessing it. `options.split` cuts it at
    /// headings only, however few, or into even parts; left out, it is cut at headings when there are at
    /// least two and into even parts otherwise. `.original` cuts it the way plain text was first cut
    /// (see `firstChapters`).
    public init(data: Data, fileName: String, options: OpenOptions = OpenOptions()) throws {
        try self.init(data: data, fileName: fileName, options: options, cacheKey: nil)
    }

    private init(metadata: BookMetadata, chapters: [ChapterInfo], detectedEncoding: TextEncoding?, storage: Storage) {
        self.metadata = metadata
        self.chapters = chapters
        self.detectedEncoding = detectedEncoding
        self.storage = storage
    }

    /// Reads the whole text once to find its chapters, keeps only where they are, and saves that under `cacheKey`.
    private init(data: Data, fileName: String, options: OpenOptions, cacheKey: String?) throws {
        let found = try Self.read(data: data, fileName: fileName, options: options)
        metadata = Self.metadata(fileName: fileName).metadata
        chapters = found.chapters
        detectedEncoding = found.detected
        guard var index = found.index else {
            storage = .blocks(found.bodies)
            return
        }
        index.detected = found.detected
        // The text is the file itself from `offset` when it is UTF-8 already; else a UTF-8 copy is kept beside the index.
        let utf8 = options.encoding == .utf8 || (options.encoding == nil && found.detected == .utf8)
        if utf8, let offset = Self.offset(of: found.text, in: data) {
            index.fileOffset = offset
            storage = .text(data, offset: offset, index)
        } else if let cacheKey, let url = ChapterIndexCache.url(cacheKey, suffix: ".text"),
                  (try? Data(found.text.utf8).write(to: url, options: .atomic)) != nil,
                  let copy = try? Data(contentsOf: url, options: .alwaysMapped) {
            storage = .text(copy, offset: 0, index)
        } else {
            storage = .text(Data(found.text.utf8), offset: 0, index)
        }
        if let cacheKey, let url = ChapterIndexCache.url(cacheKey, suffix: ".index"), let encoded = try? JSONEncoder().encode(index) {
            try? encoded.write(to: url, options: .atomic)
            ChapterIndexCache.prune()
        }
    }

    /// A book opened from an index kept from an earlier opening; nil when there is none or it no longer fits.
    private static func cached(key: String, data: Data, fileName: String) -> TXTBook? {
        guard let url = ChapterIndexCache.url(key, suffix: ".index"), let encoded = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(TextIndex.self, from: encoded), !index.entries.isEmpty else { return nil }
        let source: Data, offset: Int
        if let fileOffset = index.fileOffset {
            source = data
            offset = fileOffset
        } else {
            guard let copyURL = ChapterIndexCache.url(key, suffix: ".text"),
                  let copy = try? Data(contentsOf: copyURL, options: .alwaysMapped) else { return nil }
            ChapterIndexCache.touch(copyURL)
            source = copy
            offset = 0
        }
        guard index.entries.allSatisfy({ $0.start >= 0 && $0.start <= $0.end && offset + $0.end <= source.count }) else { return nil }
        ChapterIndexCache.touch(url)
        let chapters = index.entries.enumerated().map { number, entry in
            ChapterInfo(index: number, title: entry.title, automatic: entry.automatic, madeUpTitle: entry.madeUpTitle, weight: entry.weight)
        }
        return TXTBook(metadata: metadata(fileName: fileName).metadata, chapters: chapters, detectedEncoding: index.detected,
                       storage: .text(source, offset: offset, index))
    }

    /// Where the UTF-8 bytes of `text` start in `data`: 0, or 3 after a byte-order mark; nil when they are not its bytes.
    private static func offset(of text: String, in data: Data) -> Int? {
        var text = text
        return text.withUTF8 { utf8 -> Int? in
            let offset = data.count - utf8.count
            guard offset == 0 || (offset == 3 && data.starts(with: [0xEF, 0xBB, 0xBF])) else { return nil }
            let same = data.withUnsafeBytes { raw in
                utf8.isEmpty || memcmp(raw.baseAddress! + offset, utf8.baseAddress!, utf8.count) == 0
            }
            return same ? offset : nil
        }
    }

    /// "Author - Title.txt" is the common naming for plain text books.
    static func metadata(fileName: String) -> (metadata: BookMetadata, title: String) {
        var title = fileName
        var author = ""
        if let dash = fileName.range(of: " - ") {
            author = String(fileName[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
            title = String(fileName[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        // A name of that form already gives the book a title; any other name is only the file's.
        return (BookMetadata(title: title, author: author, titleFromFile: author.isEmpty), title)
    }

    /// Where a text's chapters are, so each can be cut into blocks again on its own, exactly as when the whole text
    /// was cut: the lines it spans, the bytes of those lines, which of them are headings, and how the whole file
    /// breaks its lines.
    struct TextIndex: Codable, Sendable {
        struct Entry: Codable, Sendable {
            var title: String
            var automatic: Bool
            var madeUpTitle: Bool
            var weight: Int
            /// The chapter's lines in the UTF-8 text, from the start of its first line to the end of its last, without
            /// the line break after it.
            var start: Int
            var end: Int
            var lines: Int
            /// The lines, counted from the chapter's first, that are headings.
            var headings: [Int]
            /// The line after the chapter's last is text that does not start a paragraph: the last line is a hard line.
            var nextHard: Bool
            /// Blocks the chapter has, to check it was made again the same.
            var blocks: Int
        }

        var shape: Shape
        var entries: [Entry]
        var detected: TextEncoding?
        /// Where the text starts in the file when the file is the text in UTF-8; nil when a copy of its own is kept.
        var fileOffset: Int?
    }

    /// What reading the whole text gives: the chapters, and either where each is (`index`) or their blocks.
    private struct Reading {
        var chapters: [ChapterInfo]
        var bodies: [[Block]]
        var index: TextIndex?
        var text: String
        var detected: TextEncoding?
    }

    /// Reads the whole text and cuts it into chapters, as plain text has always been cut.
    private static func read(data: Data, fileName: String, options: OpenOptions) throws -> Reading {
        var text: String
        var detected: TextEncoding?
        if let encoding = options.encoding {
            guard let decoded = encoding.decode(data) else { throw FormatError.unreadableText }
            text = decoded
        } else {
            (text, detected) = try Self.decode(data)
        }
        // Native UTF-8, so a line's place in the bytes is found at once.
        text.makeContiguousUTF8()
        let title = metadata(fileName: fileName).title

        let pieces = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var lines = pieces.map(Line.init)
        let cut: Cut
        // Plain text was always cut automatically: its own chapters are those the first rule made, kept as
        // they were so places saved in files added before the rules changed stay on the same text.
        if options.split == .original {
            cut = try Self.firstChapters(of: &lines, title: title)
        } else {
            cut = try Self.chapters(of: &lines, title: title, options: options)
        }
        var reading = Reading(chapters: cut.chapters, bodies: cut.bodies, index: nil, text: text, detected: detected)
        guard let slices = cut.slices else { return reading }
        // Each chapter by the lines its blocks came from.
        let utf8 = text.utf8
        var entries: [TextIndex.Entry] = []
        entries.reserveCapacity(slices.count)
        for (number, slice) in slices.enumerated() {
            let first = cut.lines[slice.lowerBound].lowerBound, last = cut.lines[slice.upperBound - 1].upperBound
            var nextHard = false
            if last + 1 < lines.count {
                let next = lines[last + 1]
                nextHard = !next.isEmpty && !next.indented && !next.heading
            }
            let chapter = cut.chapters[number]
            entries.append(TextIndex.Entry(
                title: chapter.title, automatic: chapter.automatic, madeUpTitle: chapter.madeUpTitle, weight: chapter.weight,
                start: utf8.distance(from: utf8.startIndex, to: pieces[first].startIndex),
                end: utf8.distance(from: utf8.startIndex, to: pieces[last].endIndex),
                lines: last - first + 1, headings: (first...last).filter { lines[$0].heading }.map { $0 - first },
                nextHard: nextHard, blocks: cut.bodies[number].count))
        }
        reading.index = TextIndex(shape: cut.shape, entries: entries)
        reading.bodies = []
        return reading
    }

    /// Chapters cut from the lines of a whole text, with where each came from when that is known.
    struct Cut {
        var chapters: [ChapterInfo]
        var bodies: [[Block]]
        var shape: Shape
        /// The lines each block of the whole text came from.
        var lines: [ClosedRange<Int>]
        /// The blocks of the whole text each chapter is made of, before stray blank lines are dropped; nil when they
        /// could not be told.
        var slices: [Range<Int>]?
    }

    /// Some thousands of characters of the lines, from a third of the way in, for working out the language.
    static func sample(of lines: [Line], size: Int = 6000) -> String {
        var text = ""
        let from = lines.count / 3
        for index in Array(lines.indices[from...]) + Array(lines.indices[..<from]) where !lines[index].isEmpty {
            text += lines[index].text
            text += "\n"
            if text.count >= size { break }
        }
        return text
    }

    /// Cuts the lines by the rules for automatic contents. Lines found to be headings are marked in `lines`.
    static func chapters(of lines: inout [Line], title: String, options: OpenOptions) throws -> Cut {
        let rule = options.split ?? .automatic
        var headings = 0
        let finder = options.headingsByLanguage ? HeadingFinder(sample: sample(of: lines), metadata: nil) : nil
        if let finder {
            let texts = lines.map(\.text)
            let found = AutoContents.headingLines(texts, finder: finder)
            let cuts = found.sorted().map { (index: $0, title: texts[$0]) }
            // A contents listed at the top of the text stays text; its chapters start where they come again.
            let listed = AutoContents.listedContents(cuts) { from, to in lines[(from + 1)..<to].allSatisfy(\.isEmpty) }
            for (position, cut) in cuts.enumerated() where !listed.contains(position) {
                lines[cut.index].heading = true
                headings += 1
            }
        } else {
            for index in lines.indices where AutoContents.isHeadingLine(lines[index].text) {
                lines[index].heading = true
                headings += 1
            }
        }
        if options.generation >= 1, rule == .automatic || rule == .headings {
            // Generation 1: lines that are only a Roman numeral, counting up ("I", "II.", "III"), are chapters.
            for index in AutoContents.romanLines(lines.map(\.text)) where !lines[index].heading {
                lines[index].heading = true
                headings += 1
            }
        }
        if rule == .headings {
            // Asked for headings: lines that are only a chapter number count too.
            for index in AutoContents.numberLines(lines.map(\.text), soft: finder != nil) where !lines[index].heading {
                lines[index].heading = true
                headings += 1
            }
        }
        // A single heading is not a table of contents: it stays ordinary text, unless headings were asked for.
        let byHeadings: Bool
        switch rule {
        case .automatic: byHeadings = headings >= 2
        // Asked for headings in a text with none, it is still cut into even parts, not left one long chapter.
        case .headings: byHeadings = headings >= 1
        case .size, .original: byHeadings = false
        }
        if !byHeadings {
            for index in lines.indices { lines[index].heading = false }
        }
        let shape = shape(of: lines)
        let (blocks, blockLines) = Self.blocks(from: lines, shape: shape, nextHard: nil)

        // Blank lines add nothing to the length of a part, and one that falls on a cut is dropped, so no
        // part starts or ends with one.
        var size = AutoContents.automaticPartSize
        if case .size(let chosen) = rule { size = chosen }
        let parts = AutoContents.split(blocks, rule: byHeadings ? .headings : .size(size), joinsHeadingLines: options.joinsHeadingLines ?? false)
        // The parts follow one another through the blocks, with only blank lines left out between them.
        var slices: [Range<Int>]? = []
        var position = 0
        for part in parts {
            while position < blocks.count, blocks[position] == .blank { position += 1 }
            let slice = position..<(position + part.blocks.count)
            guard slice.upperBound <= blocks.count, blocks[slice.lowerBound] == part.blocks.first,
                  blocks[slice.upperBound - 1] == part.blocks.last else {
                slices = nil
                break
            }
            slices?.append(slice)
            position = slice.upperBound
        }
        var kept: [Range<Int>] = []
        var found: [(title: String, blocks: [Block])] = []
        for (number, part) in parts.enumerated() {
            let cleaned = part.blocks.withoutStrayBlanks(nearHeadings: true)
            guard !cleaned.isEmpty else { continue }
            found.append((part.title, cleaned))
            if let slices { kept.append(slices[number]) }
        }
        var counter = 0
        let even = !byHeadings
        let named = AutoChapters.named(found, lead: title, counter: &counter, even: even)
        guard !named.isEmpty else { throw FormatError.unreadableText }
        let chapters = named.enumerated().map {
            ChapterInfo(index: $0.offset, title: $0.element.title, automatic: even, madeUpTitle: $0.element.madeUp,
                        weight: AutoChapters.length(of: $0.element.blocks))
        }
        return Cut(chapters: chapters, bodies: named.map(\.blocks), shape: shape, lines: blockLines, slices: slices == nil ? nil : kept)
    }

    nonisolated(unsafe) private static let firstHeadingPattern = /^(chapter|part|book|prologue|epilogue|interlude|глава|часть|пролог|эпилог|розділ|частина|епілог|第\s*[0-9一二三四五六七八九十百千零]+\s*[章回节卷])([\s.:,—–-].*)?$/.ignoresCase()

    /// The chapters plain text was cut into before the rules for automatic contents, line for line: at lines
    /// that start with a heading word, when there are at least two, else into parts of 12 thousand characters.
    /// Kept for files read with `.original`; it must not change.
    static func firstChapters(of lines: inout [Line], title: String) throws -> Cut {
        var headings = 0
        for index in lines.indices where !lines[index].isEmpty && lines[index].length <= 90 {
            if lines[index].text.wholeMatch(of: Self.firstHeadingPattern) != nil {
                lines[index].heading = true
                headings += 1
            }
        }
        // A single heading is not a table of contents: it stays ordinary text.
        if headings < 2 {
            for index in lines.indices { lines[index].heading = false }
        }
        let shape = shape(of: lines)
        let (blocks, blockLines) = Self.blocks(from: lines, shape: shape, nextHard: nil)

        // Parts follow one another through the blocks with nothing left out: each is where its blocks are.
        var found: [(title: String, blocks: [Block], slice: Range<Int>)] = []
        if headings < 2 {
            // No usable headings: even parts. Blank lines add nothing to the length, and one that falls on a
            // cut is dropped, so no part starts or ends with one.
            var start = 0
            var length = 0
            for (index, block) in blocks.enumerated() {
                length += block.plainText.count
                if length >= 12_000, block != .blank {
                    found.append(("", Array(blocks[start...index]), start..<(index + 1)))
                    start = index + 1
                    length = 0
                }
            }
            found.append(("", Array(blocks[start...]), start..<blocks.count))
            found = found.map { ("", $0.blocks.withoutStrayBlanks(nearHeadings: true), $0.slice) }.filter { !$0.blocks.isEmpty }
            found = found.enumerated().map { ("Part \($0.offset + 1)", $0.element.blocks, $0.element.slice) }
        } else {
            var current: (title: String, blocks: [Block], slice: Range<Int>) = ("", [], 0..<0)
            for (index, block) in blocks.enumerated() {
                if case .heading(let runs, _, _) = block {
                    found.append(current)
                    current = (runs.plainText, [], index..<index)
                }
                current.blocks.append(block)
                current.slice = current.slice.lowerBound..<(index + 1)
            }
            found.append(current)
            found = found.map { ($0.title, $0.blocks.withoutStrayBlanks(nearHeadings: true), $0.slice) }.filter { !$0.blocks.isEmpty }
        }
        guard !found.isEmpty else { throw FormatError.unreadableText }
        let even = headings < 2
        let lead = !even && found[0].title.isEmpty
        if lead { found[0].title = title }
        let chapters = found.enumerated().map { index, part in
            ChapterInfo(index: index, title: part.title, automatic: even, madeUpTitle: even || (lead && index == 0),
                        weight: AutoChapters.length(of: part.blocks))
        }
        return Cut(chapters: chapters, bodies: found.map(\.blocks), shape: shape, lines: blockLines, slices: found.map(\.slice))
    }

    /// Cuts one chapter's lines into blocks again, from the text the index points at.
    static func chapter(_ entry: TextIndex.Entry, in source: Data, offset: Int, shape: Shape) throws -> [Block] {
        let from = source.startIndex + offset + entry.start, to = source.startIndex + offset + entry.end
        guard from <= to, to <= source.endIndex else { throw FormatError.unreadableText }
        let text = source[from..<to].withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(Line.init)
        guard lines.count == entry.lines else { throw FormatError.unreadableText }
        for index in entry.headings where lines.indices.contains(index) { lines[index].heading = true }
        let blocks = Self.blocks(from: lines, shape: shape, nextHard: entry.nextHard).blocks.withoutStrayBlanks(nearHeadings: true)
        guard blocks.count == entry.blocks else { throw FormatError.unreadableText }
        return blocks
    }

    /// One physical line of the file.
    struct Line {
        /// The line without whitespace at its ends and with inner tabs and runs of spaces made one space.
        var text: String
        /// The line began with whitespace: the old way of marking a new paragraph.
        var indented: Bool
        var heading = false
        var length: Int

        init(_ raw: Substring) {
            text = TextTidy.text(raw)
            indented = raw.unicodeScalars.first.map(TextTidy.isEdgeSpace) ?? false
            length = text.count
        }

        var isEmpty: Bool { text.isEmpty }
    }

    /// How the file breaks its text into lines, decided once for the whole file.
    struct Shape: Equatable, Codable {
        /// Lines are wrapped pieces of a paragraph and are put back together.
        var joinsLines = false
        /// Paragraphs are parted by an empty line, so a single empty line is not a gap of its own.
        var blankSeparated = false
    }

    /// Classifies a plain text file as one-line-per-paragraph or hard-wrapped, to decide whether lines are joined.
    static func shape(of lines: [Line]) -> Shape {
        var count = 0, indented = 0, blankBreaks = 0, indentBreaks = 0
        var lengths: [Int] = [], columns: [Int] = []
        var pairs: [(length: Int, nextWord: Int)] = []
        var stops = 0
        for index in lines.indices where !lines[index].isEmpty {
            let line = lines[index]
            count += 1
            if line.indented {
                indented += 1
                if index > 0, !lines[index - 1].isEmpty { indentBreaks += 1 }
            }
            guard index + 1 < lines.count else { continue }
            let next = lines[index + 1]
            if next.isEmpty {
                blankBreaks += 1
            } else if !next.indented, !line.heading, !next.heading {
                let scalars = line.text.unicodeScalars
                let length = scalars.count
                var word = 1
                if let first = next.text.unicodeScalars.first, !isCJK(first) {
                    word = 1 + (next.text.unicodeScalars.firstIndex(of: " ").map { next.text.unicodeScalars.distance(from: next.text.unicodeScalars.startIndex, to: $0) } ?? next.text.unicodeScalars.count)
                }
                lengths.append(length)
                columns.append(length + scalars.reduce(0) { $0 + (isCJK($1) ? 1 : 0) })
                pairs.append((length, word))
                if let last = scalars.last, lineEnders.contains(last) { stops += 1 }
            }
        }
        guard count > 0 else { return Shape() }
        var wrapped = false
        if pairs.count >= 3 {
            lengths.sort()
            columns.sort()
            let width = lengths[(lengths.count - 1) * 9 / 10]
            let full = pairs.count { $0.length + $0.nextWord > width }
            let breaks = blankBreaks + indentBreaks
            wrapped = columns[columns.count / 2] >= 40 && full * 4 >= pairs.count * 3 && stops * 2 < pairs.count
                && breaks > 0 && count <= breaks * 40
        }
        let joins = wrapped || (indented >= 2 && indented * 2 >= count)
        return Shape(joinsLines: joins, blankSeparated: joins && blankBreaks > indentBreaks)
    }

    /// Punctuation a line of verse or a whole paragraph ends with; a wrapped line seldom does.
    static let lineEnders = Set(".,;:!?…\"'”’»)—。，；：！？」』）".unicodeScalars)

    /// Chinese, Japanese and full-width characters: text in them is written without spaces between words.
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3FFFF: true
        default: false
        }
    }

    /// Turns the lines of the whole file into blocks; headings are already marked.
    static func blocks(from lines: [Line]) -> [Block] {
        blocks(from: lines, shape: shape(of: lines), nextHard: nil).blocks
    }

    /// The same for lines of a file of `shape`, with the lines each block came from. `nextHard` says what the line
    /// after the last would make of it, for the lines of one chapter.
    static func blocks(from lines: [Line], shape: Shape, nextHard: Bool?) -> (blocks: [Block], lines: [ClosedRange<Int>]) {
        var blocks: [Block] = []
        var ranges: [ClosedRange<Int>] = []
        var paragraph: String?
        var paragraphLines = 0...0
        var blanks = 0
        func flush() {
            if let text = paragraph {
                blocks.append(.paragraph([TextRun(text)]))
                ranges.append(paragraphLines)
            }
            paragraph = nil
        }
        for index in lines.indices {
            let line = lines[index]
            if line.isEmpty {
                flush()
                blanks += 1
                continue
            }
            if blanks > 0 {
                if !shape.blankSeparated || blanks >= 2 {
                    blocks.append(.blank)
                    ranges.append((index - blanks)...(index - 1))
                }
                blanks = 0
            }
            if line.heading {
                flush()
                blocks.append(.heading(line.text))
                ranges.append(index...index)
            } else if shape.joinsLines {
                if let text = paragraph, !line.indented {
                    let glue = text.unicodeScalars.last.map(isCJK) == true ? "" : " "
                    paragraph = text + glue + line.text
                    paragraphLines = paragraphLines.lowerBound...index
                } else {
                    flush()
                    paragraph = line.text
                    paragraphLines = index...index
                }
            } else {
                var style = BlockStyle.plain
                if index + 1 < lines.count {
                    let next = lines[index + 1]
                    style.hardLine = !next.isEmpty && !next.indented && !next.heading
                } else if let nextHard {
                    style.hardLine = nextHard
                }
                blocks.append(.paragraph([TextRun(line.text)], style: style))
                ranges.append(index...index)
            }
        }
        flush()
        return (blocks, ranges)
    }

    /// Works out the encoding of the text: UTF-8, UTF-16 with a byte-order mark, else what Foundation finds
    /// most likely, trying Windows-1251 and Windows-1252 first.
    static func decode(_ data: Data) throws -> (text: String, encoding: TextEncoding?) {
        if let text = String(data: data, encoding: .utf8) { return (text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text, .utf8) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return (text, .utf16) }
        var converted: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: [String.Encoding.windowsCP1251.rawValue, String.Encoding.windowsCP1252.rawValue],
            .allowLossyKey: false,
        ], convertedString: &converted, usedLossyConversion: nil)
        if encoding != 0, let converted { return (converted as String, TextEncoding(stringEncoding: String.Encoding(rawValue: encoding))) }
        if let text = String(data: data, encoding: .windowsCP1251) { return (text, .windows1251) }
        throw FormatError.unreadableText
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        switch storage {
        case .blocks(let bodies):
            return bodies.indices.contains(index) ? bodies[index] : []
        case .text(let source, let offset, let found):
            guard found.entries.indices.contains(index) else { return [] }
            return try Self.chapter(found.entries[index], in: source, offset: offset, shape: found.shape)
        }
    }

    public func resource(at path: String) -> Data? { nil }

    /// Chapters are cut from the text when asked for, not kept as blocks; for tests.
    var readsChaptersOnDemand: Bool {
        if case .text = storage { true } else { false }
    }
}

public enum BookOpener {
    private static let allowedStorage = Mutex<@Sendable (BookFormat) -> Bool>({ _ in true })

    /// Whether a format may be opened at all: the app turns off formats the reader switched off (Settings,
    /// Features), so their readers are never made. Every format by default.
    public static var isAllowed: @Sendable (BookFormat) -> Bool {
        get { allowedStorage.withLock { $0 } }
        set { allowedStorage.withLock { $0 = newValue } }
    }

    /// Opens a stored file with the reader for its format, read the way `options` asks. A book of pages opens as
    /// `PageBookContent`, one chapter a page; `options` do not apply to it. `context` names the book and a chapter
    /// the reader makes up after the file as it was added, not after the stored copy.
    public static func open(url: URL, format: BookFormat, options: OpenOptions = OpenOptions(),
                            context: OpenContext = OpenContext()) throws -> any BookContent {
        guard isAllowed(format) else { throw FormatTurnedOff(format: format) }
        return switch format {
        case .epub: try EPUBBook(url: url, options: options, context: context)
        case .fb2: try FB2Book(url: url, zipped: false, options: options, context: context)
        case .fb2zip: try FB2Book(url: url, zipped: true, options: options, context: context)
        case .txt: try TXTBook(url: url, options: options, context: context)
        case .mobi, .azw3: try MOBIBook(url: url, options: options, context: context)
        case .chm: try CHMBook(url: url, options: options, context: context)
        case .docx: try DOCXBook(url: url, options: options, context: context)
        case .odt: try ODTBook(url: url, options: options, context: context)
        case .rtf: try RTFBook(url: url, options: options, context: context)
        case .html: try HTMLBook(url: url, options: options, context: context)
        case .mhtml: try MHTMLBook(url: url, options: options, context: context)
        case .markdown: try MarkdownBook(url: url, options: options, context: context)
        case .umd: try UMDBook(url: url, options: options, context: context)
        case .pdf, .djvu, .cbz, .cbr, .cb7: PageBookContent(try PageBookOpener.open(url: url, format: format))
        }
    }
}

/// A book in a format the reader switched off in Settings, Features.
public struct FormatTurnedOff: LocalizedError, Equatable, Sendable {
    public let format: BookFormat
    public var errorDescription: String? {
        String(localized: "\(format.label) books are turned off in Settings, Features.", bundle: .main)
    }
}
