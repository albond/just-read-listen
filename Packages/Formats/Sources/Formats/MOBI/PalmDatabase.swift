import Foundation

/// Why a Mobipocket or Kindle file cannot be opened.
public enum MOBIError: Error, Equatable, LocalizedError {
    /// The book is locked with DRM to someone's device or account.
    case protected
    /// Not a Palm database, or one that holds no book.
    case notABook
    /// A Kindle format this reader does not open (Topaz, KFX).
    case unsupportedKind(String)
    /// The file is cut short or its tables point outside it.
    case damaged(String)

    public var errorDescription: String? {
        switch self {
        case .protected: String(localized: "This book is protected with DRM, so it can only be read in the app it was bought for.", bundle: .main)
        case .notABook: String(localized: "This file is not a Mobipocket or Kindle book.", bundle: .main)
        case .unsupportedKind(let kind): String(localized: "\(kind) books cannot be opened.", bundle: .main)
        case .damaged(let part): String(localized: "The book is damaged: \(part).", bundle: .main)
        }
    }
}

/// Big-endian reads from bytes that may be cut short: a read past the end gives nil, never a crash.
struct BigEndian {
    let data: Data

    init(_ data: Data) { self.data = data }

    var count: Int { data.count }

    func u8(_ offset: Int) -> UInt8? {
        guard offset >= 0, offset < data.count else { return nil }
        return data[data.startIndex + offset]
    }

    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base]) << 24 | UInt32(data[base + 1]) << 16 | UInt32(data[base + 2]) << 8 | UInt32(data[base + 3])
    }

    /// A u32 that stands for a record number or an offset: nil when absent (0xFFFFFFFF) or unreadable.
    func index(_ offset: Int) -> Int? {
        guard let value = u32(offset), value != 0xFFFF_FFFF else { return nil }
        return Int(value)
    }

    func bytes(_ offset: Int, _ length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset + length <= data.count else { return nil }
        return data[(data.startIndex + offset)..<(data.startIndex + offset + length)]
    }

    func tag(_ offset: Int) -> String? {
        bytes(offset, 4).map { String(decoding: $0, as: UTF8.self) }
    }

    func starts(with magic: String, at offset: Int = 0) -> Bool {
        guard let found = bytes(offset, magic.utf8.count) else { return false }
        return found.elementsEqual(magic.utf8)
    }
}

/// A Palm database: a 78-byte header, a list of record offsets, and the records one after another.
/// Records are slices of the file's bytes, so a memory-mapped file is not copied.
struct PalmDatabase: Sendable {
    let data: Data
    /// The database's own name, 31 bytes at most, with underscores for spaces.
    let name: String
    /// Type and creator, such as "BOOK" and "MOBI", or "TEXt" and "REAd" for a plain PalmDOC book.
    let type: String
    let creator: String
    private let offsets: [Int]

    init(data: Data) throws {
        let reader = BigEndian(data)
        guard data.count >= 78, let count = reader.u16(76) else { throw MOBIError.notABook }
        self.data = data
        let nameBytes = data.prefix(32).prefix { $0 != 0 }
        name = String(decoding: nameBytes, as: UTF8.self)
        type = reader.tag(60) ?? ""
        creator = reader.tag(64) ?? ""
        var offsets: [Int] = []
        offsets.reserveCapacity(Int(count) + 1)
        var previous = 0
        for record in 0..<Int(count) {
            guard let offset = reader.u32(78 + record * 8) else { throw MOBIError.damaged("the record list is cut short") }
            // Offsets go up; a record past the end of the file or out of order is taken as empty.
            let clamped = min(max(Int(offset), previous), data.count)
            offsets.append(clamped)
            previous = clamped
        }
        offsets.append(data.count)
        self.offsets = offsets
    }

    var count: Int { offsets.count - 1 }

    /// The bytes of a record; empty for a record number that is not in the database.
    func record(_ index: Int) -> Data {
        guard index >= 0, index < count else { return Data() }
        return data[(data.startIndex + offsets[index])..<(data.startIndex + offsets[index + 1])]
    }
}
