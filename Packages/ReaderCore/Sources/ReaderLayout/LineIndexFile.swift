import Foundation

/// One stored line index: the line tables of a book's chapters at one layout key, in a little-endian
/// binary file (header, key, per-chapter directory, records).
public struct LineIndexFile: Sendable {
    public static let magic: UInt32 = 0x494C_524A  // "JRLI"
    static let headerSize = 64
    static let slotSize = 40

    /// A chapter's place in the file.
    public struct Slot: Sendable, Hashable {
        public var hash: Data
        var offset: Int
        var length: Int
        public var lines: Int
        public var runs: Int
        public var heightQ: Int
        var sum: UInt32
    }

    public enum Failure: Error { case truncated, badMagic, otherVersion, badSum, malformed }

    public let width: Int
    public let key: Data
    /// One per chapter; nil for a chapter not built.
    public let slots: [Slot?]
    private let data: Data

    public var chapterCount: Int { slots.count }
    /// Every chapter has a record.
    public var isComplete: Bool { slots.allSatisfy { $0 != nil } }

    /// Reads the header and the directory and checks their sum; records are checked when they are read.
    public init(_ data: Data) throws {
        guard data.count >= Self.headerSize else { throw Failure.truncated }
        let base = data.startIndex
        func u16(_ at: Int) -> UInt16 { data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self)) } }
        func u32(_ at: Int) -> UInt32 { data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) } }
        guard u32(0) == Self.magic else { throw Failure.badMagic }
        guard u16(4) == LineIndexVersion.format, u16(6) == LineIndexVersion.algorithm else { throw Failure.otherVersion }
        let keyLength = Int(u32(8)), count = Int(u32(12)), directory = Int(u32(16))
        guard keyLength < 1 << 20, count < 1 << 20, directory == Self.headerSize + keyLength,
              data.count >= directory + count * Self.slotSize else { throw Failure.truncated }
        var header = Data(data[base..<(base + Self.headerSize)])
        header.replaceSubrange(56..<64, with: Data(count: 8))
        var summed = header
        summed.append(data[(base + Self.headerSize)..<(base + directory + count * Self.slotSize)])
        guard Data(data[(base + 56)..<(base + 64)]) == summed.sha256.prefix(8) else { throw Failure.badSum }
        width = Int(u16(20))
        key = Data(data[(base + Self.headerSize)..<(base + directory)])
        var slots: [Slot?] = []
        slots.reserveCapacity(count)
        for chapter in 0..<count {
            let at = directory + chapter * Self.slotSize
            let offset = Int(u32(at + 16)), length = Int(u32(at + 20))
            guard offset != 0 else {
                slots.append(nil)
                continue
            }
            guard offset >= directory + count * Self.slotSize, offset + length <= data.count else { throw Failure.malformed }
            slots.append(Slot(hash: Data(data[(base + at)..<(base + at + 16)]), offset: offset, length: length, lines: Int(u32(at + 24)),
                              runs: Int(u32(at + 28)), heightQ: Int(Int32(bitPattern: u32(at + 32))), sum: u32(at + 36)))
        }
        self.slots = slots
        self.data = data
    }

    /// The raw record of a chapter whose hash is `hash`, its sum checked; nil when absent, of another text or damaged.
    public func record(chapter: Int, hash: Data) -> Data? {
        guard slots.indices.contains(chapter), let slot = slots[chapter], slot.hash == hash else { return nil }
        let base = data.startIndex
        let record = Data(data[(base + slot.offset)..<(base + slot.offset + slot.length)])
        guard Self.sum(record) == slot.sum else { return nil }
        return record
    }

    /// The table of a chapter whose hash is `hash`; nil when absent, of another text, or failing its sum or its
    /// structure.
    public func table(chapter: Int, hash: Data) -> LineTable? {
        guard let record = record(chapter: chapter, hash: hash), let table = try? LineTable(decoding: record),
              let slot = slots[chapter], table.count == slot.lines, table.runCount == slot.runs, table.heightQ == slot.heightQ
        else { return nil }
        return table
    }

    /// Every record as it is stored, by chapter, for writing the file again with more chapters.
    func records() -> [Int: (hash: Data, record: Data)] {
        var found: [Int: (Data, Data)] = [:]
        for (chapter, slot) in slots.enumerated() {
            guard let slot, let record = record(chapter: chapter, hash: slot.hash) else { continue }
            found[chapter] = (slot.hash, record)
        }
        return found
    }

    static func sum(_ record: Data) -> UInt32 {
        record.sha256.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    /// The bytes of a file holding `records` (encoded tables by chapter) out of `chapterCount` chapters.
    public static func encode(key: LayoutFingerprint, chapterCount: Int, records: [Int: (hash: Data, record: Data)]) -> Data {
        var head = CanonicalBytes()
        head.u32(magic)
        head.u16(LineIndexVersion.format)
        head.u16(LineIndexVersion.algorithm)
        head.u32(UInt32(key.bytes.count))
        head.u32(UInt32(chapterCount))
        let directory = headerSize + key.bytes.count
        head.u32(UInt32(directory))
        head.u16(UInt16(clamping: key.width))
        var header = head.data
        header.append(Data(count: headerSize - header.count))
        var slots = CanonicalBytes()
        var body = Data()
        var offset = directory + chapterCount * slotSize
        for chapter in 0..<chapterCount {
            guard let (hash, record) = records[chapter], hash.count == 16,
                  let table = try? LineTable(decoding: record) else {
                slots.bytes(Data(count: slotSize))
                continue
            }
            slots.bytes(hash)
            slots.u32(UInt32(offset))
            slots.u32(UInt32(record.count))
            slots.u32(UInt32(table.count))
            slots.u32(UInt32(table.runCount))
            slots.u32(UInt32(bitPattern: Int32(clamping: table.heightQ)))
            slots.u32(sum(record))
            body.append(record)
            offset += record.count
        }
        var summed = header
        summed.append(key.bytes)
        summed.append(slots.data)
        header.replaceSubrange(56..<64, with: summed.sha256.prefix(8))
        var file = header
        file.append(key.bytes)
        file.append(slots.data)
        file.append(body)
        return file
    }
}
