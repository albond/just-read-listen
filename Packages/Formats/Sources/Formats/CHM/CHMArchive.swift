import Foundation
import ReaderCore

/// A Microsoft HTML Help file (.chm), read-only and memory-mapped; content is decoded from LZX on demand.
public struct CHMArchive: Sendable {
    /// One file of the archive.
    public struct Entry: Sendable, Hashable {
        /// The name as stored, with its leading slash: "/index.htm", "#SYSTEM", "::DataSpace/NameList".
        public var name: String
        public var section: Int
        public var offset: Int
        public var length: Int
    }

    /// What the #SYSTEM file says about the book.
    public struct System: Sendable, Hashable {
        public var title: String?
        /// The page shown first, as an archive path without its leading slash.
        public var defaultTopic: String?
        /// The contents (.hhc) and index (.hhk) files.
        public var contentsFile: String?
        public var indexFile: String?
        /// The name the help file was compiled under, without extension.
        public var compiledFile: String?
        /// Windows language code of the book.
        public var locale: UInt32?
    }

    private let data: Data
    /// Entries by their name folded for lookup (see `key`).
    private let entries: [String: Entry]
    /// Every entry in directory order, which is name order.
    public let list: [Entry]
    /// Windows language code from the header; `system.locale` is the one to prefer.
    public let headerLocale: UInt32
    public private(set) var system = System()
    private let contentStart: Int
    private let compressed: Compressed?

    /// Section 1: where its LZX stream is and how it was cut.
    struct Compressed: Sendable {
        /// Byte range of the stream within the file.
        var start: Int
        var length: Int
        var windowBits: Int
        /// Frames between resets.
        var resetFrames: Int
        /// Compressed offset of each frame, relative to `start`.
        var frameOffsets: [Int]
        var uncompressedLength: Int
        let cache: CHMIntervalCache
    }

    static let frameSize = LZXDecoder.frameSize
    static let resetTablePath = "::DataSpace/Storage/MSCompressed/Transform/{7FC28940-9D31-11D0-9B27-00A0C91E9C7C}/InstanceData/ResetTable"
    static let contentPath = "::DataSpace/Storage/MSCompressed/Content"
    static let controlPath = "::DataSpace/Storage/MSCompressed/ControlData"

    public init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        self.data = data
        let bytes = CHMBytes(data)
        guard bytes.count >= 0x58, bytes.u32(0) == 0x4653_5449 /* "ITSF" */ else { throw FormatError.unsupported("not a CHM file") }
        let version = bytes.u32(4)
        headerLocale = bytes.u32(0x14)
        let directoryStart = bytes.int64(0x48)
        let directoryLength = bytes.int64(0x50)
        guard directoryStart > 0, directoryLength > 0, directoryStart <= bytes.count, directoryLength <= bytes.count - directoryStart else {
            throw FormatError.damagedEntry("CHM header")
        }
        if version >= 3, bytes.u32(8) >= 0x60, bytes.count >= 0x60 {
            contentStart = bytes.int64(0x58)
        } else {
            contentStart = directoryStart + directoryLength
        }
        guard contentStart >= 0, contentStart <= bytes.count else { throw FormatError.damagedEntry("CHM header") }

        // The directory: an ITSP header, then chunks.
        guard bytes.u32(directoryStart) == 0x5053_5449 /* "ITSP" */ else { throw FormatError.damagedEntry("CHM directory") }
        let headerLength = Int(bytes.u32(directoryStart + 8))
        let chunkSize = Int(bytes.u32(directoryStart + 0x10))
        let firstListing = Int(Int32(bitPattern: bytes.u32(directoryStart + 0x20)))
        let chunkCount = Int(bytes.u32(directoryStart + 0x2C))
        let chunksStart = directoryStart + headerLength
        guard chunkSize >= 0x20, chunkSize <= 1 << 20, headerLength >= 0x20, chunksStart <= bytes.count,
              chunkCount <= (bytes.count - chunksStart) / chunkSize else {
            throw FormatError.damagedEntry("CHM directory")
        }
        var list: [Entry] = []
        var seen = Set<Int>()
        // Listing chunks are followed from the first by their links; a broken chain is read in chunk order.
        var chunk = firstListing
        while chunk >= 0, chunk < chunkCount, !seen.contains(chunk) {
            seen.insert(chunk)
            let at = chunksStart + chunk * chunkSize
            guard bytes.u32(at) == 0x4C47_4D50 /* "PMGL" */ else { break }
            Self.readListing(bytes, at: at, size: chunkSize, into: &list)
            chunk = Int(Int32(bitPattern: bytes.u32(at + 0x10)))
        }
        if seen.count < chunkCount {
            for index in 0..<chunkCount where !seen.contains(index) {
                let at = chunksStart + index * chunkSize
                if bytes.u32(at) == 0x4C47_4D50 { Self.readListing(bytes, at: at, size: chunkSize, into: &list) }
            }
        }
        var entries: [String: Entry] = [:]
        entries.reserveCapacity(list.count)
        for entry in list where entries[Self.key(entry.name)] == nil { entries[Self.key(entry.name)] = entry }
        self.entries = entries
        self.list = list

        compressed = try Self.compressedSection(bytes, entries: entries, contentStart: contentStart)
        system = Self.readSystem((try? read("#SYSTEM")) ?? Data())
    }

    /// Reads the entries of one PMGL chunk: name, section, offset and length, each length and number an ENCINT.
    private static func readListing(_ bytes: CHMBytes, at start: Int, size: Int, into list: inout [Entry]) {
        let free = Int(bytes.u32(start + 4))
        let end = start + size - min(max(free, 0), size - 0x14)
        var at = start + 0x14
        while at < end {
            guard let nameLength = bytes.encint(&at), nameLength > 0, at + nameLength <= end else { return }
            let name = bytes.string(at, nameLength)
            at += nameLength
            guard let section = bytes.encint(&at), let offset = bytes.encint(&at), let length = bytes.encint(&at) else { return }
            list.append(Entry(name: name, section: section, offset: offset, length: length))
        }
    }

    private static func compressedSection(_ bytes: CHMBytes, entries: [String: Entry], contentStart: Int) throws -> Compressed? {
        guard entries.values.contains(where: { $0.section == 1 && $0.length > 0 }) else { return nil }
        func stored(_ path: String) throws -> Entry {
            guard let entry = entries[key(path)], entry.section == 0, entry.offset <= bytes.count - contentStart,
                  entry.length <= bytes.count - contentStart - entry.offset else {
                throw FormatError.damagedEntry(path)
            }
            return entry
        }
        let control = try stored(controlPath)
        let content = try stored(contentPath)
        let table = try stored(resetTablePath)
        // Control data: its size in words, "LZXC", version, reset interval, window size, cache size.
        let controlAt = contentStart + control.offset
        guard control.length >= 24, bytes.u32(controlAt + 4) == 0x4358_5A4C /* "LZXC" */ else {
            throw FormatError.unsupported("CHM compression")
        }
        var resetInterval = Int(bytes.u32(controlAt + 12))
        var windowSize = Int(bytes.u32(controlAt + 16))
        if bytes.u32(controlAt + 8) == 2 {
            resetInterval *= frameSize
            windowSize *= frameSize
        }
        guard windowSize > 0, windowSize <= 1 << 21, windowSize & (windowSize - 1) == 0 else { throw FormatError.unsupported("LZX window of \(windowSize) bytes") }
        let windowBits = windowSize.trailingZeroBitCount
        guard LZXDecoder.positionSlots(windowBits: windowBits) != nil else { throw FormatError.unsupported("LZX window of \(windowSize) bytes") }
        // No help file resets less often than every few megabytes; a larger number is damage, and would have
        // whole intervals of that size decoded at once.
        guard resetInterval >= frameSize, resetInterval <= 256 << 20, resetInterval % frameSize == 0 else {
            throw FormatError.damagedEntry(controlPath)
        }

        // Reset table: version, entry count, entry size, header size, uncompressed and compressed length,
        // frame size, then the compressed offset of each frame.
        let tableAt = contentStart + table.offset
        guard table.length >= 0x28 else { throw FormatError.damagedEntry(resetTablePath) }
        let count = Int(bytes.u32(tableAt + 4))
        let entrySize = Int(bytes.u32(tableAt + 8))
        let headerSize = Int(bytes.u32(tableAt + 12))
        let uncompressed = bytes.int64(tableAt + 0x10)
        let frame = bytes.int64(tableAt + 0x20)
        // Every frame has an entry, so the table also bounds how long the section can be.
        guard frame == frameSize, entrySize == 8 || entrySize == 4, uncompressed >= 0, headerSize >= 0x28,
              headerSize + count * entrySize <= table.length, uncompressed <= count * frameSize else {
            throw FormatError.damagedEntry(resetTablePath)
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(count)
        for index in 0..<count {
            let at = tableAt + headerSize + index * entrySize
            let offset = entrySize == 8 ? bytes.int64(at) : Int(bytes.u32(at))
            guard offset >= 0, offset <= content.length else { throw FormatError.damagedEntry(resetTablePath) }
            offsets.append(offset)
        }
        guard !offsets.isEmpty || uncompressed == 0 else { throw FormatError.damagedEntry(resetTablePath) }
        let frames = resetInterval / frameSize
        let intervalBytes = resetInterval
        // About 4 MiB of decoded text and pictures, and never less than two intervals unless they are huge: an
        // interval of many megabytes is kept alone, so the cache never holds hundreds of them.
        let byteLimit = intervalBytes > 8 << 20 ? intervalBytes : max(4 << 20, intervalBytes * 2)
        return Compressed(start: contentStart + content.offset, length: content.length, windowBits: windowBits, resetFrames: frames,
                          frameOffsets: offsets, uncompressedLength: uncompressed, cache: CHMIntervalCache(byteLimit: byteLimit))
    }

    /// Reads the records of #SYSTEM: a version, then code, length and data, again and again.
    private static func readSystem(_ data: Data) -> System {
        var system = System()
        let bytes = CHMBytes(data)
        guard bytes.count >= 4 else { return system }
        var at = 4
        var strings: [UInt16: Data] = [:]
        while at + 4 <= bytes.count {
            let code = UInt16(truncatingIfNeeded: bytes.u32(at))
            let length = Int(UInt16(truncatingIfNeeded: bytes.u32(at) >> 16))
            at += 4
            guard at + length <= bytes.count else { break }
            if code == 4, length >= 4 {
                system.locale = bytes.u32(at)
            } else if strings[code] == nil {
                strings[code] = bytes.slice(at, length)
            }
            at += length
        }
        let encoding = CHMText.encoding(locale: system.locale ?? 0)
        func text(_ code: UInt16) -> String? {
            guard var raw = strings[code] else { return nil }
            if let zero = raw.firstIndex(of: 0) { raw = raw[raw.startIndex..<zero] }
            let decoded = CHMText.decode(raw, fallback: encoding).trimmingCharacters(in: .whitespacesAndNewlines)
            return decoded.isEmpty ? nil : decoded
        }
        system.contentsFile = text(0).map(path)
        system.indexFile = text(1).map(path)
        system.defaultTopic = text(2).map(path)
        system.title = text(3)
        system.compiledFile = text(6)
        return system
    }

    /// Folds a file name for lookup: no leading slash, forward slashes, no case. Help files are made on
    /// Windows, so their links seldom agree with the stored names on case.
    static func key(_ name: String) -> String {
        var name = name.replacingOccurrences(of: "\\", with: "/")
        while name.hasPrefix("/") { name.removeFirst() }
        return name.lowercased()
    }

    /// A stored name or a link as a book path: no leading slash, forward slashes, case kept.
    static func path(_ name: String) -> String {
        var name = name.replacingOccurrences(of: "\\", with: "/")
        while name.hasPrefix("/") { name.removeFirst() }
        return name
    }

    // MARK: Reading

    /// The entry for a name, with or without its leading slash, in any case.
    public func entry(_ name: String) -> Entry? { entries[Self.key(name)] }

    public func contains(_ name: String) -> Bool { entry(name) != nil }

    /// How many bytes a file holds, or nil when there is no such file.
    public func size(of name: String) -> Int? { entry(name)?.length }

    /// The files a reader would open: every name that is not internal ("::", "#", "$") and not a folder.
    public var files: [String] {
        list.compactMap { entry in
            let name = entry.name
            guard !name.hasSuffix("/"), !name.hasPrefix("::"), !name.hasPrefix("#"), !name.hasPrefix("$"),
                  !name.hasPrefix("/#"), !name.hasPrefix("/$") else { return nil }
            return Self.path(name)
        }
    }

    public func read(_ name: String) throws -> Data {
        guard let entry = entry(name) else { throw FormatError.missingEntry(name) }
        return try read(entry)
    }

    public func read(_ entry: Entry) throws -> Data {
        guard entry.length > 0 else { return Data() }
        switch entry.section {
        case 0:
            let start = contentStart + entry.offset
            guard entry.offset >= 0, entry.offset <= data.count - contentStart, entry.length <= data.count - start else {
                throw FormatError.damagedEntry(entry.name)
            }
            return data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + entry.length))
        case 1:
            guard let compressed else { throw FormatError.damagedEntry(entry.name) }
            return try readCompressed(entry, compressed)
        default:
            throw FormatError.unsupported("CHM content section \(entry.section)")
        }
    }

    private func readCompressed(_ entry: Entry, _ section: Compressed) throws -> Data {
        guard entry.offset >= 0, entry.offset <= section.uncompressedLength, entry.length <= section.uncompressedLength - entry.offset else {
            throw FormatError.damagedEntry(entry.name)
        }
        let end = entry.offset + entry.length
        let intervalBytes = section.resetFrames * Self.frameSize
        let first = entry.offset / intervalBytes
        let last = (end - 1) / intervalBytes
        if first == last {
            let interval = try decodedInterval(first, section)
            let from = entry.offset - first * intervalBytes
            guard from + entry.length <= interval.count else { throw FormatError.damagedEntry(entry.name) }
            return interval.subdata(in: (interval.startIndex + from)..<(interval.startIndex + from + entry.length))
        }
        var output = Data(capacity: entry.length)
        for index in first...last {
            let interval = try decodedInterval(index, section)
            let base = index * intervalBytes
            let from = max(entry.offset, base) - base
            let to = min(end, base + interval.count) - base
            guard from < to else { throw FormatError.damagedEntry(entry.name) }
            output.append(interval[(interval.startIndex + from)..<(interval.startIndex + to)])
        }
        guard output.count == entry.length else { throw FormatError.damagedEntry(entry.name) }
        return output
    }

    /// The decoded bytes of one reset interval: from the cache, or decoded now.
    private func decodedInterval(_ index: Int, _ section: Compressed) throws -> Data {
        if let known = section.cache.interval(index) { return known }
        let intervalBytes = section.resetFrames * Self.frameSize
        let firstFrame = index * section.resetFrames
        guard section.frameOffsets.indices.contains(firstFrame) else { throw FormatError.damagedEntry(Self.contentPath) }
        let nextFrame = firstFrame + section.resetFrames
        let start = section.frameOffsets[firstFrame]
        let end = section.frameOffsets.indices.contains(nextFrame) ? section.frameOffsets[nextFrame] : section.length
        let outputLength = min(intervalBytes, section.uncompressedLength - index * intervalBytes)
        guard start <= end, section.start + end <= data.count, outputLength > 0 else { throw FormatError.damagedEntry(Self.contentPath) }
        let decoded = try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let slice = UnsafeRawBufferPointer(rebasing: raw[(section.start + start)..<(section.start + end)])
            return try LZXDecoder.decompress(slice, windowBits: section.windowBits, outputLength: outputLength, firstFrame: firstFrame)
        }
        section.cache.store(decoded, at: index)
        return decoded
    }
}

/// The most recently used decoded intervals of one archive. Decoding happens outside the lock, so two pages
/// read at once never wait on each other; at worst an interval is decoded twice.
final class CHMIntervalCache: Sendable {
    private let cache: CostCache<Int, Data>

    init(byteLimit: Int) {
        cache = CostCache(limit: byteLimit)
    }

    func interval(_ index: Int) -> Data? {
        cache.value(for: index)
    }

    func store(_ data: Data, at index: Int) {
        cache.set(data, for: index, cost: data.count)
    }
}

/// Little-endian numbers and ENCINTs from a block of bytes; out of range reads give zero.
struct CHMBytes {
    let data: Data
    var count: Int { data.count }

    init(_ data: Data) { self.data = data }

    func byte(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < data.count else { return 0 }
        return data[data.startIndex + offset]
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let i = data.startIndex + offset
        return UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
    }

    /// A 64-bit number, as an Int; files past what an Int holds are not real, and read as -1.
    func int64(_ offset: Int) -> Int {
        let value = UInt64(u32(offset)) | UInt64(u32(offset + 4)) << 32
        return value > UInt64(Int.max) ? -1 : Int(value)
    }

    func slice(_ offset: Int, _ length: Int) -> Data {
        guard offset >= 0, length >= 0, offset + length <= data.count else { return Data() }
        return data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + length))
    }

    func string(_ offset: Int, _ length: Int) -> String {
        let raw = slice(offset, length)
        return String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
    }

    /// A variable-length number: seven bits a byte, most significant first, the high bit set on all but the last.
    func encint(_ offset: inout Int) -> Int? {
        var value = 0
        for _ in 0..<9 {
            guard offset < data.count else { return nil }
            let byte = self.byte(offset)
            offset += 1
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 == 0 { return value }
        }
        return nil
    }
}
