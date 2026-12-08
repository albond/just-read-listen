import Foundation

/// The header in a book's first record (or the first record of the KF8 part of a combined file): the
/// PalmDOC header, the MOBI header after it, and the EXTH metadata after that.
struct MOBIHeader {
    enum Compression: Equatable {
        case none, palmDOC, huffCDIC
    }

    /// The number of the record that holds this header; record numbers below are counted from it.
    let base: Int
    let compression: Compression
    let textLength: Int
    let textRecordCount: Int
    let encryption: Int
    /// False for a plain PalmDOC book, which has nothing after its first 16 bytes.
    let hasMOBI: Bool
    let version: Int
    let utf8: Bool
    let title: String
    let locale: Int
    /// Absolute record numbers; nil when the file does not have one.
    let firstNonText: Int?
    let firstResource: Int?
    let huffRecord: Int?
    let huffCount: Int
    let ncxIndex: Int?
    let skeletonIndex: Int?
    let fragmentIndex: Int?
    let fdstRecord: Int?
    let fdstCount: Int
    /// Bits saying which entries are appended to the end of every text record.
    let trailingFlags: Int
    let exth: [Int: [Data]]

    init(database: PalmDatabase, record: Int) throws {
        base = record
        let header = BigEndian(database.record(record))
        guard header.count >= 16, let method = header.u16(0) else { throw MOBIError.damaged("the first record is missing") }
        switch method {
        case 1: compression = .none
        case 2: compression = .palmDOC
        case 17480: compression = .huffCDIC
        default: throw MOBIError.damaged("unknown compression \(method)")
        }
        textLength = Int(header.u32(4) ?? 0)
        textRecordCount = Int(header.u16(8) ?? 0)
        hasMOBI = header.starts(with: "MOBI", at: 16)
        encryption = hasMOBI ? Int(header.u16(12) ?? 0) : 0
        guard hasMOBI else {
            version = 0
            utf8 = false
            title = ""
            locale = 0
            firstNonText = nil
            firstResource = nil
            huffRecord = nil
            huffCount = 0
            ncxIndex = nil
            skeletonIndex = nil
            fragmentIndex = nil
            fdstRecord = nil
            fdstCount = 0
            trailingFlags = 0
            exth = [:]
            return
        }
        let length = Int(header.u32(20) ?? 0)
        version = Int(header.u32(36) ?? 0)
        utf8 = header.u32(28) == 65001
        locale = Int(header.u32(92) ?? 0)
        func field(_ offset: Int) -> Int? {
            // A field the header is too short to have is absent.
            guard offset + 4 <= 16 + length, let value = header.index(offset) else { return nil }
            return value
        }
        func relative(_ offset: Int) -> Int? { field(offset).map { $0 + record } }
        firstNonText = relative(0x50)
        firstResource = relative(0x6C)
        huffRecord = relative(0x70)
        huffCount = field(0x74) ?? 0
        trailingFlags = length >= 0xE4 && version >= 5 ? Int(header.u16(0xF2) ?? 0) : 0
        ncxIndex = relative(0xF4)
        if version >= 8 {
            fdstRecord = relative(0xC0)
            fdstCount = field(0xC4) ?? 0
            fragmentIndex = relative(0xF8)
            skeletonIndex = relative(0xFC)
        } else {
            fdstRecord = nil
            fdstCount = 0
            fragmentIndex = nil
            skeletonIndex = nil
        }

        var exth: [Int: [Data]] = [:]
        let flags = Int(header.u32(0x80) ?? 0)
        let start = 16 + length
        if flags & 0x40 != 0, header.starts(with: "EXTH", at: start), let count = header.u32(start + 8) {
            var offset = start + 12
            for _ in 0..<min(Int(count), 10_000) {
                guard let type = header.u32(offset), let size = header.u32(offset + 4), size >= 8,
                      let value = header.bytes(offset + 8, Int(size) - 8) else { break }
                exth[Int(type), default: []].append(value)
                offset += Int(size)
            }
        }
        self.exth = exth
        let utf8 = self.utf8
        if let offset = field(0x54), let size = field(0x58), size > 0, let bytes = header.bytes(offset, size) {
            title = MOBIText.decode(bytes, utf8: utf8)
        } else {
            title = ""
        }
    }

    func string(_ type: Int) -> String? {
        exth[type]?.lazy.map { MOBIText.decode($0, utf8: self.utf8).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    func strings(_ type: Int) -> [String] {
        (exth[type] ?? []).map { MOBIText.decode($0, utf8: utf8).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func number(_ type: Int) -> Int? {
        guard let value = exth[type]?.first, !value.isEmpty, value.count <= 4 else { return nil }
        return value.reduce(0) { $0 << 8 | Int($1) }
    }
}

/// Text of a Mobipocket book: UTF-8, or Windows-1252 in older books.
enum MOBIText {
    static func decode(_ bytes: Data, utf8: Bool) -> String {
        var text = utf8 ? String(decoding: bytes, as: UTF8.self) : windows1252(bytes)
        if text.contains("\0") { text = text.replacingOccurrences(of: "\0", with: "") }
        return text
    }

    static func windows1252(_ bytes: Data) -> String {
        FormatSupport.decodeWindows1252(bytes)
    }

    /// UTF-8 bytes of the text, for markup that will be read as UTF-8.
    static func utf8Bytes(_ bytes: Data, utf8: Bool) -> [UInt8] {
        if utf8 {
            if HTMLEntities.scanUTF8(bytes).valid { return [UInt8](bytes) }
            return Array(String(decoding: bytes, as: UTF8.self).utf8)
        }
        return Array(windows1252(bytes).utf8)
    }
}
