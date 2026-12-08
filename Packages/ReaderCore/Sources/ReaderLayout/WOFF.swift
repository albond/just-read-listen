import Compression
import Foundation

/// Turns a WOFF 1.0 web font into the plain sfnt (TrueType or OpenType) file Core Graphics can read.
/// WOFF2 needs Brotli and a glyph transform and is not handled.
enum WOFF {
    /// Largest font accepted, packed or unpacked.
    static let sizeLimit = 30 * 1024 * 1024

    static func isWOFF(_ data: Data) -> Bool { data.starts(with: [0x77, 0x4F, 0x46, 0x46]) }
    static func isWOFF2(_ data: Data) -> Bool { data.starts(with: [0x77, 0x4F, 0x46, 0x32]) }

    private struct Entry {
        var tag: UInt32
        var offset: Int
        var packed: Int
        var original: Int
        var checksum: UInt32
    }

    /// The sfnt file inside a WOFF 1.0 file, or nil when the data is not one or is damaged.
    static func sfnt(from data: Data) -> Data? {
        guard data.count >= 44, data.count <= sizeLimit, isWOFF(data) else { return nil }
        let bytes = [UInt8](data)
        func u32(_ at: Int) -> Int {
            Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        let count = Int(bytes[12]) << 8 | Int(bytes[13])
        guard count > 0, u32(8) <= bytes.count, 44 + 20 * count <= bytes.count else { return nil }
        return build(bytes: bytes, flavor: u32(4), count: count, totalSize: u32(16))
    }

    private static func build(bytes: [UInt8], flavor: Int, count: Int, totalSize: Int) -> Data? {
        func u32(_ at: Int) -> Int? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        }
        guard totalSize <= sizeLimit else { return nil }
        var entries: [Entry] = []
        var sum = 12 + 16 * count
        for index in 0 ..< count {
            let at = 44 + 20 * index
            guard let tag = u32(at), let offset = u32(at + 4), let packed = u32(at + 8),
                  let original = u32(at + 12), let checksum = u32(at + 16),
                  offset >= 44 + 20 * count, packed <= original,
                  offset + packed <= bytes.count, original <= sizeLimit else { return nil }
            entries.append(Entry(tag: UInt32(tag), offset: offset, packed: packed, original: original, checksum: UInt32(checksum)))
            sum += (original + 3) & ~3
            if sum > sizeLimit { return nil }
        }
        entries.sort { $0.tag < $1.tag }
        for (a, b) in zip(entries, entries.dropFirst()) where a.tag == b.tag { return nil }

        var out = [UInt8](repeating: 0, count: sum)
        func put32(_ value: UInt32, at: Int) {
            out[at] = UInt8(value >> 24 & 0xFF); out[at + 1] = UInt8(value >> 16 & 0xFF)
            out[at + 2] = UInt8(value >> 8 & 0xFF); out[at + 3] = UInt8(value & 0xFF)
        }
        func put16(_ value: Int, at: Int) {
            out[at] = UInt8(value >> 8 & 0xFF); out[at + 1] = UInt8(value & 0xFF)
        }
        var power = 1, selector = 0
        while power * 2 <= count { power *= 2; selector += 1 }
        put32(UInt32(truncatingIfNeeded: flavor), at: 0)
        put16(count, at: 4)
        put16(power * 16, at: 6)
        put16(selector, at: 8)
        put16(count * 16 - power * 16, at: 10)

        var cursor = 12 + 16 * count
        for (index, entry) in entries.enumerated() {
            let record = 12 + 16 * index
            put32(entry.tag, at: record)
            put32(entry.checksum, at: record + 4)
            put32(UInt32(cursor), at: record + 8)
            put32(UInt32(entry.original), at: record + 12)
            if entry.packed < entry.original {
                // A zlib stream: two header bytes, then raw deflate (the checksum at the end is not needed).
                guard entry.packed > 2, bytes[entry.offset] & 0x0F == 8 else { return nil }
                let written = out.withUnsafeMutableBufferPointer { destination in
                    bytes.withUnsafeBufferPointer { source in
                        compression_decode_buffer(destination.baseAddress! + cursor, entry.original,
                                                  source.baseAddress! + entry.offset + 2, entry.packed - 2,
                                                  nil, COMPRESSION_ZLIB)
                    }
                }
                guard written == entry.original else { return nil }
            } else {
                out.replaceSubrange(cursor ..< cursor + entry.original, with: bytes[entry.offset ..< entry.offset + entry.original])
            }
            cursor += (entry.original + 3) & ~3
        }
        return Data(out)
    }
}
