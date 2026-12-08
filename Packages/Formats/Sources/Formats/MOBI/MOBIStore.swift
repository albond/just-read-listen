import Compression
import Foundation
import ReaderCore
import Synchronization

/// The text and resources of one Mobipocket book: text records unpacked on demand, the most recent few hundred
/// kept, image and font records read when asked for. Safe to use from several threads.
final class MOBIStore: Sendable {
    let database: PalmDatabase
    let header: MOBIHeader
    /// The record numbers of the text, in order.
    private let textRecords: [Int]
    /// The unpacked size of every text record but the last, as the header gives it.
    private let recordSize: Int
    private let huff: HuffCDIC?
    /// The first resource record (images, fonts, stylesheets of KF8), as an absolute record number.
    let firstResource: Int?

    /// Unpacked text records kept: a few chapters' worth, so a long book never holds its whole text twice.
    static let keptRecords = 384
    static let cachedRecordBytes = keptRecords * 4096

    private struct IrregularState {
        /// The whole text, once a record turned out not to have the usual size and offsets had to be counted.
        var whole: Data?
        var irregular = false
    }

    private let recordCache = CostCache<Int, Data>(limit: MOBIStore.cachedRecordBytes)
    private let irregularState = Mutex(IrregularState())

    init(database: PalmDatabase, header: MOBIHeader, firstResource: Int?) throws {
        self.database = database
        self.header = header
        self.firstResource = firstResource
        let first = header.base + 1
        let last = min(first + header.textRecordCount, database.count, header.firstNonText ?? Int.max)
        textRecords = first < last ? Array(first..<last) : []
        recordSize = Int(BigEndian(database.record(header.base)).u16(10) ?? 4096)
        if header.compression == .huffCDIC {
            guard let start = header.huffRecord, header.huffCount > 0 else { throw MOBIError.damaged("the Huffman tables are missing") }
            let dictionaries = (1..<max(1, header.huffCount)).map { database.record(start + $0) }
            huff = try HuffCDIC(huff: database.record(start), dictionaries: dictionaries)
        } else {
            huff = nil
        }
    }

    /// The length of the unpacked text, as the header gives it.
    var length: Int { header.textLength }

    /// The unpacked bytes of the text in `range`; bytes past the end are left out.
    func text(_ range: Range<Int>) -> Data {
        guard !range.isEmpty, range.lowerBound >= 0, recordSize > 0 else { return Data() }
        let regular = irregularState.withLock { !$0.irregular }
        if regular {
            var result = Data()
            result.reserveCapacity(range.count)
            let firstRecord = range.lowerBound / recordSize
            let lastRecord = (range.upperBound - 1) / recordSize
            for record in firstRecord...lastRecord where record < textRecords.count {
                let bytes = unpacked(record)
                if bytes.count != recordSize, record != textRecords.count - 1 {
                    // Not the usual size: offsets must be counted through the whole text.
                    irregularState.withLock { $0.irregular = true }
                    return text(range)
                }
                let start = max(range.lowerBound - record * recordSize, 0)
                let end = min(range.upperBound - record * recordSize, bytes.count)
                if start < end { result.append(bytes[(bytes.startIndex + start)..<(bytes.startIndex + end)]) }
            }
            return result
        }
        let whole = wholeText()
        let lower = min(range.lowerBound, whole.count), upper = min(range.upperBound, whole.count)
        return whole.subdata(in: (whole.startIndex + lower)..<(whole.startIndex + upper))
    }

    /// The whole unpacked text.
    func wholeText() -> Data {
        if let known = irregularState.withLock({ $0.whole }) { return known }
        var whole = Data()
        whole.reserveCapacity(max(length, 0))
        for record in textRecords.indices { whole.append(unpacked(record)) }
        irregularState.withLock { state in
            state.whole = whole
            state.irregular = true
        }
        recordCache.removeAll()
        return whole
    }

    /// One text record, unpacked: the entries appended to its end taken off first.
    private func unpacked(_ record: Int) -> Data {
        if let known = recordCache.value(for: record) { return known }
        let raw = Self.withoutTrailingEntries(database.record(textRecords[record]), flags: header.trailingFlags)
        let bytes: Data
        switch header.compression {
        // The record itself, a slice of the mapped file: nothing is copied.
        case .none: bytes = raw
        case .palmDOC: bytes = PalmDOC.decompress(raw)
        case .huffCDIC: bytes = huff?.decompress(raw) ?? Data()
        }
        recordCache.set(bytes, for: record, cost: max(bytes.count, 1))
        return bytes
    }

    /// Takes off the entries a writer appends to every text record. Each flag bit above the lowest stands for
    /// one entry whose size is written backwards at its end; the lowest bit for the bytes of a character that
    /// goes on in the next record.
    static func withoutTrailingEntries(_ record: Data, flags: Int) -> Data {
        guard flags > 0 else { return record }
        var end = record.count
        let reader = BigEndian(record)
        var bits = flags >> 1
        while bits != 0 {
            if bits & 1 != 0 {
                // The size is in the last bytes, most significant first; a byte with the top bit set begins it.
                var size = 0
                for offset in max(0, end - 4)..<end {
                    let byte = Int(reader.u8(offset) ?? 0)
                    if byte & 0x80 != 0 { size = 0 }
                    size = size << 7 | (byte & 0x7F)
                }
                end -= min(size, end)
            }
            bits >>= 1
        }
        if flags & 1 != 0, end > 0 {
            let extra = Int(reader.u8(end - 1) ?? 0) & 3 + 1
            end -= min(extra, end)
        }
        return record.prefix(end)
    }

    // MARK: Resources

    /// A resource record by its number counted from the first resource: an image, a font (unpacked and
    /// unscrambled) or a stylesheet. Nil for a record that holds no resource.
    func resource(_ number: Int) -> Data? {
        guard let firstResource, number >= 0, number < database.count, firstResource + number < database.count else { return nil }
        let record = database.record(firstResource + number)
        let reader = BigEndian(record)
        if reader.starts(with: "FONT") { return Self.font(record) }
        if reader.starts(with: "CRES") { return record.count > 12 ? Data(record.dropFirst(12)) : nil }
        for marker in ["FLIS", "FCIS", "SRCS", "DATP", "RESC", "BOUN", "FDST", "INDX", "EOF", "kind", "CMET", "PAGE", "CONT"]
        where reader.starts(with: marker) {
            return nil
        }
        return record.isEmpty ? nil : Data(record)
    }

    /// Whether a resource record holds a font, without unpacking it.
    func isFont(_ number: Int) -> Bool {
        guard let firstResource, number >= 0, number < database.count else { return false }
        return BigEndian(database.record(firstResource + number)).starts(with: "FONT")
    }

    /// A font record: a header, then the font file, its first bytes scrambled with a key and the whole perhaps zlib-packed.
    static func font(_ record: Data) -> Data? {
        let reader = BigEndian(record)
        guard let size = reader.index(4), let flags = reader.u32(8), let start = reader.index(12),
              start <= record.count else { return nil }
        var body = [UInt8](record.dropFirst(start))
        if flags & 2 != 0, let keyLength = reader.index(16), let keyStart = reader.index(20), keyLength > 0,
           let key = reader.bytes(keyStart, keyLength).map([UInt8].init) {
            for index in 0..<min(1040, body.count) { body[index] ^= key[index % key.count] }
        }
        guard flags & 1 != 0 else { return Data(body) }
        // A zlib stream: two bytes of header before the deflated data, which is what Compression reads.
        guard body.count > 2, size > 0, size < 64 << 20 else { return nil }
        var output = [UInt8](repeating: 0, count: size)
        let written = body.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                compression_decode_buffer(destination.baseAddress!, size, source.baseAddress! + 2, source.count - 2, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return Data(output.prefix(written))
    }

    /// Whether a record looks like the first resource: an image or one of the records that come among them.
    static func looksLikeResource(_ record: Data) -> Bool {
        let reader = BigEndian(record)
        if record.starts(with: [0xFF, 0xD8]) || record.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true }
        return ["GIF8", "BM", "FONT", "RESC", "CRES", "FLIS", "FCIS", "DATP", "SRCS"]
            .contains { reader.starts(with: $0) }
    }
}
