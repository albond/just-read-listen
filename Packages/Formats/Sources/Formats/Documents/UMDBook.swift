import Foundation
import ReaderCore
import Synchronization

/// A UMD e-book (`.umd`), the format of Chinese mobile readers. Only text books are read; picture books are refused.
public struct UMDBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let text: UMD.Text
    /// Byte ranges of the chapters in the inflated text; empty when the book was cut by the app.
    private let ranges: [Range<Int>]
    private let titles: [String]
    /// Chapters of a book without contents of its own, cut when it was opened.
    private let cut: DocumentSupport.Parts?

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        let file = try UMD.File(data: data)
        guard file.kind == 1 else { throw FormatError.unsupported("UMD picture book") }
        let text = UMD.Text(data: data, blocks: file.textBlocks, length: file.contentLength)
        self.text = text
        let total = text.length
        metadata = DocumentSupport.metadata(title: file.title, author: file.author, language: "zh", cover: file.cover,
                                            fileName: fallbackTitle)
        var starts = file.offsets.map { min(max(0, $0), total) }
        // Offsets must climb; a book whose offsets do not is read as one text and cut by the app.
        let ordered = zip(starts, starts.dropFirst()).allSatisfy { $0 <= $1 }
        let chosen: Bool
        switch options.split {
        case .headings, .size: chosen = true
        default: chosen = false
        }
        if starts.isEmpty || !ordered || chosen {
            starts = []
            let blocks = UMD.blocks(text.string(in: 0..<total), title: nil)
            let parts = try DocumentSupport.parts(of: blocks, title: metadata.title, options: options)
            cut = parts
            ranges = []
            titles = []
            chapters = parts.chapters
            return
        }
        cut = nil
        var ranges: [Range<Int>] = []
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : total
            ranges.append(start..<max(start, end))
        }
        self.ranges = ranges
        let titles = ranges.indices.map { index in index < file.titles.count ? TextTidy.text(file.titles[index]) : "" }
        self.titles = titles
        chapters = ranges.enumerated().map { index, range in
            let title = titles[index]
            return ChapterInfo(index: index, title: title.isEmpty ? "Chapter \(index + 1)" : title, automatic: title.isEmpty,
                               weight: range.count / 2)
        }
    }

    public func blocks(inChapter index: Int) throws -> [Block] {
        if let cut { return try cut.blocks(index) }
        guard ranges.indices.contains(index) else { return [] }
        return UMD.blocks(text.string(in: ranges[index]), title: titles[index].isEmpty ? nil : titles[index])
    }

    public func resource(at path: String) -> Data? { path == "cover" ? metadata.cover : nil }
}

enum UMD {
    static let magic: [UInt8] = [0x89, 0x9B, 0x9A, 0xDE]

    /// The records of a UMD file, read without inflating the text.
    struct File {
        var kind = 0
        var title: String?
        var author: String?
        var contentLength: Int?
        var offsets: [Int] = []
        var titles: [String] = []
        var cover: Data?
        /// Where each compressed block of the text lies in the file, in reading order.
        var textBlocks: [Range<Int>] = []

        init(data: Data) throws {
            guard data.count > 9, data.prefix(4).elementsEqual(UMD.magic) else { throw FormatError.unsupported("not a UMD file") }
            let base = data.startIndex
            func byte(_ at: Int) -> UInt8 { data[base + at] }
            var index = 4
            var claim: (type: UInt16, id: UInt32)?
            var blocks: [(id: UInt32, range: Range<Int>)] = []
            var order: [UInt32] = []
            while index < data.count {
                let mark = byte(index)
                if mark == 0x23 { // "#"
                    guard index + 5 <= data.count else { break }
                    let type = data.u16(index + 1)
                    let length = Int(byte(index + 4))
                    guard length >= 5, index + length <= data.count else { break }
                    let body = (index + 5)..<(index + length)
                    index += length
                    claim = nil
                    switch type {
                    case 0x01:
                        guard body.count >= 1 else { break }
                        kind = Int(byte(body.lowerBound))
                    case 0x02: title = Self.utf16(data, body)
                    case 0x03: author = Self.utf16(data, body)
                    case 0x0B:
                        if body.count >= 4 { contentLength = Int(data.u32(body.lowerBound)) }
                    case 0x81, 0x82, 0x83, 0x84, 0x86, 0x87:
                        if body.count >= 4 { claim = (type, data.u32(body.upperBound - 4)) }
                    default:
                        break
                    }
                } else if mark == 0x24 { // "$"
                    guard index + 9 <= data.count else { break }
                    let id = data.u32(index + 1)
                    let length = Int(data.u32(index + 5))
                    guard length >= 9, index + length <= data.count else { break }
                    let body = (index + 9)..<(index + length)
                    index += length
                    if let owner = claim, owner.id == id {
                        switch owner.type {
                        case 0x81:
                            order = stride(from: body.lowerBound, to: body.upperBound - 3, by: 4).map { data.u32($0) }
                        case 0x82:
                            cover = data.subdata(in: (base + body.lowerBound)..<(base + body.upperBound))
                        case 0x83:
                            offsets = stride(from: body.lowerBound, to: body.upperBound - 3, by: 4).map { Int(data.u32($0)) }
                        case 0x84:
                            titles = Self.titles(data, body)
                        default:
                            break
                        }
                    } else {
                        blocks.append((id, body))
                    }
                    claim = nil
                } else {
                    break
                }
            }
            // The index names the text blocks in reading order; without one, or when it names blocks the file
            // does not have, they are read in the order they are stored.
            if !order.isEmpty, order.count == blocks.count {
                var byID: [UInt32: Range<Int>] = [:]
                for block in blocks { byID[block.id] = block.range }
                let sorted = order.compactMap { byID[$0] }
                textBlocks = sorted.count == blocks.count ? sorted : blocks.map(\.range)
            } else {
                textBlocks = blocks.map(\.range)
            }
        }

        static func utf16(_ data: Data, _ range: Range<Int>) -> String {
            let bytes = data.subdata(in: (data.startIndex + range.lowerBound)..<(data.startIndex + range.lowerBound + range.count / 2 * 2))
            return (String(data: bytes, encoding: .utf16LittleEndian) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        }

        /// Chapter titles: a byte with the length, then that many bytes of UTF-16LE, again and again.
        static func titles(_ data: Data, _ range: Range<Int>) -> [String] {
            var titles: [String] = []
            var index = range.lowerBound
            while index < range.upperBound {
                let length = Int(data[data.startIndex + index])
                index += 1
                guard index + length <= range.upperBound else { break }
                titles.append(utf16(data, index..<(index + length)))
                index += length
            }
            return titles
        }
    }

    /// The text of the book, inflated a block at a time and kept while it is read.
    final class Text: Sendable {
        static let blockSize = 0x8000

        private let data: Data
        private let blocks: [Range<Int>]
        /// Bytes of text once inflated.
        let length: Int
        private let blockCache = CostCache<Int, Data>(limit: 8 * Text.blockSize)
        /// Set once a block came out of another size than the rest: then the whole text is inflated.
        private let whole = Mutex<Data?>(nil)

        init(data: Data, blocks: [Range<Int>], length: Int?) {
            self.data = data
            self.blocks = blocks
            let size = Self.blockSize
            // The stated length fits the blocks when each but the last holds 32 KB; else the text is read whole.
            if let length, length > (blocks.count - 1) * size, length <= blocks.count * size {
                self.length = length
            } else {
                var all = Data()
                for index in blocks.indices { all.append(Self.inflate(data, blocks[index]) ?? Data()) }
                self.length = all.count
                whole.withLock { $0 = all }
            }
        }

        static func inflate(_ data: Data, _ range: Range<Int>) -> Data? {
            let compressed = data.subdata(in: (data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound))
            // A block holds 32 KB of text; anything far larger is a damaged or hostile file.
            return DocumentSupport.inflate(compressed, zlib: true, limit: 4 << 20)
        }

        /// The text of a byte range of the inflated stream, with the paragraph separators made line breaks.
        func string(in range: Range<Int>) -> String {
            let bytes = self.bytes(in: range)
            var units = [UInt16]()
            units.reserveCapacity(bytes.count / 2)
            bytes.withUnsafeBytes { raw in
                let count = raw.count / 2
                for index in 0..<count {
                    let unit = UInt16(raw[index * 2]) | UInt16(raw[index * 2 + 1]) << 8
                    switch unit {
                    case 0x2029, 0x2028: units.append(0x0A)
                    case 0: continue
                    default: units.append(unit)
                    }
                }
            }
            return String(decoding: units, as: UTF16.self)
        }

        private func bytes(in range: Range<Int>) -> Data {
            let clamped = range.clamped(to: 0..<length)
            guard !clamped.isEmpty else { return Data() }
            if let full = whole.withLock({ $0 }) {
                return full.subdata(in: clamped.clamped(to: 0..<full.count))
            }
            let size = Self.blockSize
            let first = clamped.lowerBound / size
            let last = (clamped.upperBound - 1) / size
            var joined = Data()
            for index in first...min(last, blocks.count - 1) {
                guard let part = block(index) else { break }
                if let full = whole.withLock({ $0 }) {
                    return full.subdata(in: clamped.clamped(to: 0..<full.count))
                }
                joined.append(part)
            }
            let start = clamped.lowerBound - first * size
            return joined.subdata(in: min(start, joined.count)..<min(start + clamped.count, joined.count))
        }

        private func block(_ index: Int) -> Data? {
            if let found = blockCache.value(for: index) { return found }
            guard let inflated = Self.inflate(data, blocks[index]) else { return nil }
            if index < blocks.count - 1, inflated.count != Self.blockSize {
                var all = Data()
                for at in blocks.indices { all.append(at == index ? inflated : Self.inflate(data, blocks[at]) ?? Data()) }
                whole.withLock { $0 = all }
                blockCache.removeAll()
                return inflated
            }
            blockCache.set(inflated, for: index, cost: max(inflated.count, 1))
            return inflated
        }
    }

    /// The lines of a chapter as paragraphs, under its title. The first line goes when it only repeats the title.
    static func blocks(_ text: String, title: String?) -> [Block] {
        var blocks: [Block] = []
        if let title { blocks.append(.heading(title, level: 2)) }
        var first = true
        var blanks = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let clean = TextTidy.text(line)
            if clean.isEmpty {
                blanks += 1
                continue
            }
            if first, let title, clean == TextTidy.text(title) {
                first = false
                blanks = 0
                continue
            }
            if blanks > 1, !first { blocks.append(.blank) }
            first = false
            blanks = 0
            blocks.append(.paragraph([TextRun(clean)]))
        }
        return blocks
    }
}
