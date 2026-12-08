import Foundation
import ReaderCore

/// The text of one book kept for the shelf's search through every book, with a folded copy for byte search.
/// A cache in Caches; read memory-mapped.
public struct TextIndexFile: Sendable {
    public static let magic: UInt32 = 0x4954_524A  // "JRTI"
    /// Changes whenever the bytes or the folding change, so an older file is made again. Format 1 holds a text read
    /// with parser generation 0; format 2 (the same bytes) one read with a newer generation, named in the header, so
    /// a build that knows no generation never takes its block numbers for its own.
    public static let format: UInt16 = 1
    public static let generationFormat: UInt16 = 2

    /// The format of a file holding a text read with a parser generation.
    public static func format(generation: Int) -> UInt16 { generation > 0 ? generationFormat : format }
    static let headerSize = 32

    public enum Failure: Error { case truncated, badMagic, otherVersion, badSum, malformed, tooBig }

    public let chapterCount: Int
    public let blockCount: Int
    /// The parser generation the text was read with.
    public let generation: Int
    private let data: Data
    private let chapterTable: Int
    private let foldedTable: Int
    private let textTable: Int
    private let foldedStart: Int
    private let foldedLength: Int
    private let textStart: Int

    /// The file's size in bytes.
    public var size: Int { data.count }

    /// Reads the header and the tables and checks their sum.
    public init(_ data: Data) throws {
        guard data.count >= Self.headerSize else { throw Failure.truncated }
        func u16(_ at: Int) -> UInt16 { data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self)) } }
        func u32(_ at: Int) -> UInt32 { data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) } }
        guard u32(0) == Self.magic else { throw Failure.badMagic }
        let format = u16(4)
        guard format == Self.format || format == Self.generationFormat else { throw Failure.otherVersion }
        guard (format == Self.format) == (u16(6) == 0) else { throw Failure.malformed }
        let chapters = Int(u32(8)), blocks = Int(u32(12)), folded = Int(u32(16)), text = Int(u32(20))
        let tables = Self.headerSize, tablesLength = (chapters + 1 + 2 * (blocks + 1)) * 4
        guard chapters < 1 << 24, blocks < 1 << 28, data.count == tables + tablesLength + folded + text else { throw Failure.truncated }
        let base = data.startIndex
        var summed = Data(data[base..<(base + Self.headerSize)])
        summed.replaceSubrange(24..<28, with: Data(count: 4))
        summed.append(data[(base + tables)..<(base + tables + tablesLength)])
        guard Data(data[(base + 24)..<(base + 28)]) == summed.sha256.prefix(4) else { throw Failure.badSum }
        chapterCount = chapters
        blockCount = blocks
        generation = Int(u16(6))
        chapterTable = tables
        foldedTable = tables + (chapters + 1) * 4
        textTable = foldedTable + (blocks + 1) * 4
        foldedStart = textTable + (blocks + 1) * 4
        foldedLength = folded
        textStart = foldedStart + folded
        self.data = data
        guard self.u32(chapterTable + chapters * 4) == blocks, self.u32(foldedTable + blocks * 4) == folded,
              self.u32(textTable + blocks * 4) == text else { throw Failure.malformed }
    }

    /// Reads a file mapped, never copied into memory.
    public init(contentsOf url: URL) throws {
        try self.init(Data(contentsOf: url, options: .alwaysMapped))
    }

    private func u32(_ at: Int) -> Int {
        data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
    }

    // MARK: Making

    /// Makes the file a chapter at a time; the texts are those of the chapter's blocks, in order, as the page shows them.
    public struct Builder: Sendable {
        private var chapterFirst: [UInt32] = [0]
        private var foldedStarts: [UInt32] = [0]
        private var textStarts: [UInt32] = [0]
        private var folded: [UInt8] = []
        private var text: [UInt8] = []
        /// The parser generation the text is read with.
        public var generation = 0

        public init() {}

        public mutating func add(chapter blocks: [String]) {
            for block in blocks {
                if !block.isEmpty {
                    text.append(contentsOf: block.utf8)
                    // The folded text never holds a zero byte of its own: that byte ends a block.
                    folded.append(contentsOf: BookSearch.folded(block).utf8.lazy.filter { $0 != 0 })
                }
                folded.append(0)
                foldedStarts.append(UInt32(truncatingIfNeeded: folded.count))
                textStarts.append(UInt32(truncatingIfNeeded: text.count))
            }
            chapterFirst.append(UInt32(foldedStarts.count - 1))
        }

        /// The bytes of the file; nil past 4 GB of text.
        public func finish() -> Data? {
            guard folded.count < Int(UInt32.max), text.count < Int(UInt32.max) else { return nil }
            var tables = Data()
            func put(_ value: UInt32, into out: inout Data) { withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) } }
            for value in chapterFirst { put(value, into: &tables) }
            for value in foldedStarts { put(value, into: &tables) }
            for value in textStarts { put(value, into: &tables) }
            var header = Data()
            put(TextIndexFile.magic, into: &header)
            withUnsafeBytes(of: TextIndexFile.format(generation: generation).littleEndian) { header.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(clamping: max(generation, 0)).littleEndian) { header.append(contentsOf: $0) }
            put(UInt32(chapterFirst.count - 1), into: &header)
            put(UInt32(foldedStarts.count - 1), into: &header)
            put(UInt32(folded.count), into: &header)
            put(UInt32(text.count), into: &header)
            header.append(Data(count: 8))
            let sum = (header + tables).sha256.prefix(4)
            header.replaceSubrange(24..<28, with: sum)
            var out = header
            out.reserveCapacity(header.count + tables.count + folded.count + text.count)
            out.append(tables)
            out.append(contentsOf: folded)
            out.append(contentsOf: text)
            return out
        }
    }

    // MARK: Reading

    /// A block of the book.
    public struct Place: Hashable, Sendable {
        public var chapter: Int
        public var block: Int
    }

    /// The text of a block as the page shows it.
    public func text(of place: Place) -> String {
        let index = blockIndex(place)
        guard index >= 0, index < blockCount else { return "" }
        let from = u32(textTable + index * 4), to = u32(textTable + (index + 1) * 4)
        let base = data.startIndex + textStart
        return String(decoding: data[(base + from)..<(base + to)], as: UTF8.self)
    }

    private func blockIndex(_ place: Place) -> Int {
        guard place.chapter >= 0, place.chapter < chapterCount else { return -1 }
        let first = u32(chapterTable + place.chapter * 4), next = u32(chapterTable + (place.chapter + 1) * 4)
        return place.block >= 0 && first + place.block < next ? first + place.block : -1
    }

    /// The block that holds a byte of the folded texts: the last whose folded text starts at or before it.
    private func place(ofFolded offset: Int) -> Place {
        var low = 0, high = blockCount - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if u32(foldedTable + middle * 4) <= offset { low = middle } else { high = middle - 1 }
        }
        var first = 0, last = chapterCount - 1
        while first < last {
            let middle = (first + last + 1) / 2
            if u32(chapterTable + middle * 4) <= low { first = middle } else { last = middle - 1 }
        }
        // Chapters with no blocks share their first block with the next one: the block belongs to the last of them.
        return Place(chapter: first, block: low - u32(chapterTable + first * 4))
    }

    /// What a search of the folded texts found: how many times the folded words occur (up to `countLimit`), and the
    /// first `blockLimit` blocks that hold them, in reading order.
    public struct Finds: Sendable {
        public var count: Int
        public var blocks: [Place]
    }

    /// Looks for words already folded (`BookSearch.folded`) in every block. A zero byte in them finds nothing.
    public func finds(folded words: String, blockLimit: Int, countLimit: Int = 10_000) -> Finds {
        let needle = Array(words.utf8)
        guard !needle.isEmpty, !needle.contains(0), foldedLength > 0 else { return Finds(count: 0, blocks: []) }
        var count = 0
        var blocks: [Place] = []
        data.withUnsafeBytes { raw in
            guard let start = raw.baseAddress?.advanced(by: foldedStart) else { return }
            needle.withUnsafeBytes { wanted in
                var at = 0
                var lastBlockEnd = -1
                while at < foldedLength, count < countLimit,
                      let found = memmem(start + at, foldedLength - at, wanted.baseAddress, needle.count) {
                    let offset = start.distance(to: found)
                    count += 1
                    at = offset + needle.count
                    // One entry per block: a find in a block already taken is counted, not listed again.
                    if blocks.count < blockLimit, offset >= lastBlockEnd {
                        let place = place(ofFolded: offset)
                        blocks.append(place)
                        let index = blockIndex(place)
                        lastBlockEnd = index >= 0 ? u32(foldedTable + (index + 1) * 4) : offset + 1
                    }
                }
            }
        }
        return Finds(count: count, blocks: blocks)
    }
}
