import Compression
import Foundation

public enum FormatError: Error, Equatable {
    case notAZipArchive
    case damagedEntry(String)
    case missingEntry(String)
    case unsupported(String)
    case unreadableText
}

/// Unified read-only ZIP / ZIP64 archive reader backed by memory-mapped storage (`MappedBytes`).
/// Supports stored and deflated entries, ZIP64 central directories and extra fields, self-extractor
/// prefixes, local-header recovery when the central directory is cut short, CP866/UTF-8 entry names,
/// encryption detection, decompression-bomb caps, and chunked streaming extraction.
public struct ZipArchive: Sendable {
    public struct Entry: Sendable {
        public var path: String
        public var method: Int
        public var flags: Int
        public var compressedSize: Int
        public var uncompressedSize: Int
        public var localOffset: Int

        public var size: Int { uncompressedSize }
        public var isEncrypted: Bool { flags & 0x0001 != 0 }
    }

    public static var maxEntryBytes: Int { FormatSupport.maxEntryBytes }

    let file: MappedBytes
    public let entries: [Entry]
    private let byName: [String: Int]
    /// Entry names in archive order.
    public let names: [String]

    /// How many bytes an entry holds once read, or nil when there is no such entry.
    public func size(of name: String) -> Int? { byName[name].map { entries[$0].uncompressedSize } }

    public init(url: URL) throws {
        // Books and documents may be opened in place from a share or a USB drive: map only where it is safe.
        try self.init(file: MappedBytes(url: url, options: .mappedIfSafe), allowEmpty: true)
    }

    public init(data: Data) throws {
        try self.init(file: MappedBytes(data: data), allowEmpty: true)
    }

    init(file: MappedBytes, allowEmpty: Bool) throws {
        self.file = file
        let resolved: [Entry]
        if let listed = Self.centralDirectory(file) {
            if !listed.entries.isEmpty {
                resolved = listed.entries
            } else if listed.expectedCount == 0 {
                let local = Self.localHeaders(file)
                resolved = local.isEmpty ? [] : local
            } else {
                let local = Self.localHeaders(file)
                guard !local.isEmpty else { throw FormatError.notAZipArchive }
                resolved = local
            }
        } else {
            let local = Self.localHeaders(file)
            guard !local.isEmpty else { throw FormatError.notAZipArchive }
            resolved = local
        }
        guard allowEmpty || !resolved.isEmpty else { throw FormatError.notAZipArchive }
        entries = resolved
        names = resolved.map(\.path)
        var map: [String: Int] = [:]
        map.reserveCapacity(resolved.count)
        for (index, entry) in resolved.enumerated() { map[entry.path] = index }
        byName = map
    }

    public func contains(_ name: String) -> Bool { byName[name] != nil }

    public func read(_ name: String) throws -> Data {
        guard let index = byName[name] else { throw FormatError.missingEntry(name) }
        return try read(at: index)
    }

    public func read(at index: Int) throws -> Data {
        guard entries.indices.contains(index) else { throw FormatError.missingEntry("\(index)") }
        let entry = entries[index]
        if entry.isEncrypted { throw FormatError.unsupported("encrypted zip entry") }
        let range = try bodyRange(of: entry)
        switch entry.method {
        case 0:
            guard range.count <= Self.maxEntryBytes else { throw FormatError.damagedEntry(entry.path) }
            return file.data(range)
        case 8:
            guard entry.uncompressedSize >= 0, entry.uncompressedSize <= Self.maxEntryBytes else {
                throw FormatError.damagedEntry(entry.path)
            }
            guard entry.uncompressedSize > 0 else { return Data() }
            guard !range.isEmpty else { throw FormatError.damagedEntry(entry.path) }
            return try inflateWhole(range, expected: entry.uncompressedSize, name: entry.path)
        default:
            throw FormatError.unsupported("zip method \(entry.method)")
        }
    }

    /// Hands an entry over in pieces of about `chunkSize` bytes, inflated straight from the mapped file: a large
    /// entry is written out without ever being held whole.
    public func read(_ name: String, chunkSize: Int = 1 << 20, _ body: (Data) throws -> Void) throws {
        guard let index = byName[name] else { throw FormatError.missingEntry(name) }
        try read(at: index, chunkSize: chunkSize, body)
    }

    public func read(at index: Int, chunkSize: Int = 1 << 20, _ body: (Data) throws -> Void) throws {
        guard entries.indices.contains(index) else { throw FormatError.missingEntry("\(index)") }
        let entry = entries[index]
        if entry.isEncrypted { throw FormatError.unsupported("encrypted zip entry") }
        let range = try bodyRange(of: entry)
        let chunk = max(chunkSize, 4096)
        switch entry.method {
        case 0:
            var at = range.lowerBound
            while at < range.upperBound {
                let end = min(at + chunk, range.upperBound)
                try body(file.data(at..<end))
                at = end
            }
        case 8:
            guard entry.uncompressedSize >= 0 else { throw FormatError.damagedEntry(entry.path) }
            guard entry.uncompressedSize > 0 else { return }
            guard !range.isEmpty else { throw FormatError.damagedEntry(entry.path) }
            let source = file.base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self)
            let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
            defer { output.deallocate() }
            var stream = compression_stream(dst_ptr: output, dst_size: chunk, src_ptr: source, src_size: range.count, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw FormatError.damagedEntry(entry.path)
            }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = source
            stream.src_size = range.count
            var total = 0
            while true {
                let beforeSrc = stream.src_size
                stream.dst_ptr = output
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                if produced > 0 {
                    let (nextTotal, overflow) = total.addingReportingOverflow(produced)
                    guard !overflow, nextTotal <= entry.uncompressedSize else { throw FormatError.damagedEntry(entry.path) }
                    total = nextTotal
                    try body(Data(bytes: output, count: produced))
                }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK, produced > 0 || stream.src_size < beforeSrc else {
                    throw FormatError.damagedEntry(entry.path)
                }
            }
            guard total == entry.uncompressedSize else { throw FormatError.damagedEntry(entry.path) }
        default:
            throw FormatError.unsupported("zip method \(entry.method)")
        }
    }

    // MARK: Internals shared with ComicZip

    /// Adds non-negative file offsets, returning nil when the sum overflows or exceeds `limit`.
    static func sum(_ values: Int..., limit: Int) -> Int? {
        var total = 0
        for value in values {
            guard value >= 0 else { return nil }
            let (next, overflow) = total.addingReportingOverflow(value)
            guard !overflow, next <= limit else { return nil }
            total = next
        }
        return total
    }

    /// Byte range of an entry's compressed payload inside `file`.
    func bodyRange(of entry: Entry) throws -> Range<Int> {
        let header = entry.localOffset
        guard file.u32(header) == 0x0403_4b50,
              let nameLength = file.u16(header + 26),
              let extraLength = file.u16(header + 28),
              let start = Self.sum(header, 30, nameLength, extraLength, limit: file.count),
              let end = Self.sum(start, entry.compressedSize, limit: file.count) else {
            throw FormatError.damagedEntry(entry.path)
        }
        return start..<end
    }

    /// Inflates a deflated entry whole. Uses single-shot decode when `expected` is proportional to compressed bytes,
    /// and chunked growth when `expected` is disproportionately large so a tiny fake-header bomb cannot pre-allocate hundreds of MB.
    func inflateWhole(_ range: Range<Int>, expected: Int, name: String) throws -> Data {
        let ratioCap: Int
        let (scaled, overflow) = range.count.multipliedReportingOverflow(by: 32)
        ratioCap = overflow ? Int.max : max(scaled, 8 << 20)
        if expected <= ratioCap {
            var output = Data(count: expected)
            let written = output.withUnsafeMutableBytes { destination in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, expected,
                    file.base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self), range.count,
                    nil, COMPRESSION_ZLIB
                )
            }
            guard written == expected else { throw FormatError.damagedEntry(name) }
            return output
        }

        // Disproportionately large uncompressed claim: stream-inflate into a bounded growing buffer.
        let chunk = 64 << 10
        let source = file.base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self)
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { scratch.deallocate() }
        var stream = compression_stream(dst_ptr: scratch, dst_size: chunk, src_ptr: source, src_size: range.count, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw FormatError.damagedEntry(name)
        }
        defer { compression_stream_destroy(&stream) }
        stream.src_ptr = source
        stream.src_size = range.count

        var capacity = min(expected, max(range.count.multipliedReportingOverflow(by: 4).partialValue, chunk))
        if capacity <= 0 { capacity = min(expected, chunk) }
        guard var storage = malloc(capacity) else { throw FormatError.damagedEntry(name) }
        var total = 0
        do {
            while true {
                let beforeSrc = stream.src_size
                stream.dst_ptr = scratch
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.dst_size
                if produced > 0 {
                    let (nextTotal, over) = total.addingReportingOverflow(produced)
                    guard !over, nextTotal <= expected else { throw FormatError.damagedEntry(name) }
                    if nextTotal > capacity {
                        let doubled = capacity.multipliedReportingOverflow(by: 2)
                        let grown = min(expected, max(nextTotal, doubled.overflow ? expected : doubled.partialValue))
                        guard let bigger = realloc(storage, grown) else { throw FormatError.damagedEntry(name) }
                        storage = bigger
                        capacity = grown
                    }
                    (storage + total).copyMemory(from: scratch, byteCount: produced)
                    total = nextTotal
                }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK, produced > 0 || stream.src_size < beforeSrc else {
                    throw FormatError.damagedEntry(name)
                }
            }
            guard total == expected else { throw FormatError.damagedEntry(name) }
            return Data(bytesNoCopy: storage, count: total, deallocator: .free)
        } catch {
            free(storage)
            throw error
        }
    }

    /// Inflates up to `capacity` leading bytes of a deflated entry (for image header probing).
    func inflatePrefix(_ range: Range<Int>, upTo capacity: Int) throws -> Data {
        guard capacity > 0, !range.isEmpty else { return Data() }
        let capped = min(capacity, Self.maxEntryBytes)
        var output = Data(count: capped)
        let written = output.withUnsafeMutableBytes { destination in
            compression_decode_buffer(
                destination.bindMemory(to: UInt8.self).baseAddress!, capped,
                file.base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self), range.count,
                nil, COMPRESSION_ZLIB
            )
        }
        guard written > 0 else { throw FormatError.damagedEntry("") }
        if written < capped { output.count = written }
        return output
    }

    /// Parses the central directory (including ZIP64 and self-extractor shifts).
    private static func centralDirectory(_ file: MappedBytes) -> (entries: [Entry], expectedCount: Int)? {
        let count = file.count
        guard count >= 22 else { return nil }
        var eocd = -1
        var probe = count - 22
        let lowest = max(0, count - 22 - 65_535)
        while probe >= lowest {
            if file.u32(probe) == 0x0605_4b50 { eocd = probe; break }
            probe -= 1
        }
        guard eocd >= 0, var total = file.u16(eocd + 10), var size = file.u32(eocd + 12), var start = file.u32(eocd + 16)
        else { return nil }
        let record = eocd >= 12 ? file.u64(eocd - 12) : nil
        var end = eocd
        // ZIP64: real counts and offsets live in the ZIP64 EOCD record pointed to by the locator before EOCD.
        if total == 0xFFFF || size == 0xFFFF_FFFF || start == 0xFFFF_FFFF, eocd >= 20, file.u32(eocd - 20) == 0x0706_4b50,
           let record, record < eocd, file.u32(record) == 0x0606_4b50,
           let total64 = file.u64(record + 32), let size64 = file.u64(record + 40), let start64 = file.u64(record + 48),
           size64 <= count, start64 <= count, total64 <= count / 46 {
            total = total64
            size = size64
            start = start64
            end = record
        }
        var shift = 0
        guard size <= count, start <= count else { return nil }
        if total > 0, file.u32(start) != 0x0201_4b50, end - size >= 0, file.u32(end - size) == 0x0201_4b50 {
            shift = end - size - start
            start = end - size
        }
        var entries: [Entry] = []
        entries.reserveCapacity(min(total, 100_000))
        var offset = start
        for _ in 0..<total {
            guard file.u32(offset) == 0x0201_4b50, let flags = file.u16(offset + 8), let method = file.u16(offset + 10),
                  var packed = file.u32(offset + 20), var unpacked = file.u32(offset + 24),
                  let nameLength = file.u16(offset + 28), let extraLength = file.u16(offset + 30),
                  let commentLength = file.u16(offset + 32), var local = file.u32(offset + 42),
                  Self.sum(offset, 46, nameLength, extraLength, limit: count) != nil else { break }
            let nameStart = offset + 46
            if unpacked == 0xFFFF_FFFF || packed == 0xFFFF_FFFF || local == 0xFFFF_FFFF {
                var field = nameStart + nameLength
                let fieldsEnd = field + extraLength
                while field + 4 <= fieldsEnd, let id = file.u16(field), let length = file.u16(field + 2) {
                    if id == 0x0001 {
                        var value = field + 4
                        if unpacked == 0xFFFF_FFFF, value + 8 <= fieldsEnd, let v = file.u64(value) { unpacked = v; value += 8 }
                        if packed == 0xFFFF_FFFF, value + 8 <= fieldsEnd, let v = file.u64(value) { packed = v; value += 8 }
                        if local == 0xFFFF_FFFF, value + 8 <= fieldsEnd, let v = file.u64(value) { local = v }
                        break
                    }
                    guard let nextField = Self.sum(field, 4, length, limit: fieldsEnd) else { break }
                    field = nextField
                }
            }
            let name = Self.decodeName(file.data(nameStart..<(nameStart + nameLength)), utf8Flag: flags & 0x0800 != 0)
            let at = local <= count ? local + shift : -1
            guard let nextOffset = Self.sum(offset, 46, nameLength, extraLength, commentLength, limit: count) else { break }
            offset = nextOffset
            guard packed <= count, at >= 0, at <= count else { continue }
            entries.append(Entry(path: name, method: method, flags: flags, compressedSize: packed,
                                 uncompressedSize: unpacked, localOffset: at))
        }
        return (entries, total)
    }

    /// Walks local file headers from the start when the central directory was cut off.
    private static func localHeaders(_ file: MappedBytes) -> [Entry] {
        var entries: [Entry] = []
        var offset = 0
        while file.u32(offset) == 0x0403_4b50, let flags = file.u16(offset + 6), let method = file.u16(offset + 8),
              let packed = file.u32(offset + 18), let unpacked = file.u32(offset + 22),
              let nameLength = file.u16(offset + 26), let extraLength = file.u16(offset + 28) {
            guard let dataStart = Self.sum(offset, 30, nameLength, extraLength, limit: file.count),
                  flags & 0x0008 == 0 || packed > 0,
                  let dataEnd = Self.sum(dataStart, packed, limit: file.count) else { break }
            let name = Self.decodeName(file.data((offset + 30)..<(offset + 30 + nameLength)), utf8Flag: flags & 0x0800 != 0)
            entries.append(Entry(path: name, method: method, flags: flags, compressedSize: packed,
                                 uncompressedSize: unpacked, localOffset: offset))
            offset = dataEnd
            if flags & 0x0008 != 0 {
                offset += file.u32(offset) == 0x0807_4b50 ? 16 : 12
            }
        }
        return entries
    }

    /// Names are UTF-8 when valid UTF-8; legacy Windows archivers wrote DOS CP866 when bit 11 is clear.
    static func decodeName(_ data: Data, utf8Flag: Bool) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if !utf8Flag, let text = String(data: data, encoding: FormatSupport.dosCyrillic) { return text }
        return String(decoding: data, as: UTF8.self)
    }
}

extension Data {
    func u16(_ offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
