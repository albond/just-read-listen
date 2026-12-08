import Foundation

/// One chunk of a DjVu file (EA IFF 85): a four-letter id and its data, or a FORM holding chunks of its own.
struct IFFChunk: Sendable {
    var id: String
    /// Where the data is in the file, after the id and the length.
    var range: Range<Int>
    /// For a FORM: its kind ("DJVU", "DJVM", "DJVI", "THUM", "PM44", "BM44") and the chunks in it.
    var form: String?
    var children: [IFFChunk] = []
    /// False when the file ends before the chunk does (or before something in it does).
    var complete = true

    func first(_ id: String) -> IFFChunk? { children.first { $0.id == id } }
    func all(_ id: String) -> [IFFChunk] { children.filter { $0.id == id } }
}

enum IFF {
    /// The chunk that starts at `offset` (a FORM is read with everything in it), checked to lie inside the file.
    static func chunk(in data: Data, at offset: Int, limit: Int? = nil, depth: Int = 0) throws -> IFFChunk {
        let limit = min(limit ?? data.count, data.count)
        guard offset >= 0, offset + 8 <= limit, depth < 8 else { throw PageBookError.damaged }
        let id = fourCC(data, offset)
        let length = Int(uint32(data, offset + 4))
        let start = offset + 8
        // A cut file keeps what it has: the chunk ends where its container does, and says it is incomplete.
        let end = min(start + length, limit)
        var chunk = IFFChunk(id: id, range: start..<end)
        chunk.complete = start + length <= limit
        if id == "FORM" {
            guard end - start >= 4 else { throw PageBookError.damaged }
            chunk.form = fourCC(data, start)
            chunk.children = try children(in: data, from: start + 4, to: end, depth: depth + 1)
            if chunk.children.contains(where: { !$0.complete }) { chunk.complete = false }
        }
        return chunk
    }

    /// The chunks between two offsets, one after another, each padded to an even length.
    static func children(in data: Data, from: Int, to end: Int, depth: Int) throws -> [IFFChunk] {
        var chunks: [IFFChunk] = []
        var offset = from
        while offset + 8 <= end {
            let child = try chunk(in: data, at: offset, limit: end, depth: depth)
            chunks.append(child)
            let length = Int(uint32(data, offset + 4))
            offset += 8 + length + (length & 1)
        }
        return chunks
    }

    /// The top FORM of a whole file: after the "AT&T" mark when there is one.
    static func file(_ data: Data) throws -> IFFChunk {
        var offset = 0
        if data.count >= 4, fourCC(data, 0) == "AT&T" { offset = 4 }
        let form = try chunk(in: data, at: offset)
        guard form.id == "FORM" else { throw PageBookError.unsupported("This DjVu file") }
        return form
    }

    static func bytes(_ data: Data, _ range: Range<Int>) -> [UInt8] {
        let base = data.startIndex
        return [UInt8](data[(base + range.lowerBound)..<(base + range.upperBound)])
    }

    static func fourCC(_ data: Data, _ offset: Int) -> String {
        let base = data.startIndex
        let bytes = data[(base + offset)..<(base + offset + 4)]
        return String(decoding: bytes.map { $0 >= 0x20 && $0 < 0x7f ? $0 : 0x3f }, as: UTF8.self)
    }

    static func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base]) << 24 | UInt32(data[base + 1]) << 16 | UInt32(data[base + 2]) << 8 | UInt32(data[base + 3])
    }
}

/// A small reader of big-endian numbers and strings over bytes, that throws instead of reading past the end.
struct ByteReader {
    let bytes: [UInt8]
    var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var atEnd: Bool { position >= bytes.count }
    var remaining: Int { bytes.count - position }

    mutating func u8() throws -> Int {
        guard position < bytes.count else { throw PageBookError.damaged }
        defer { position += 1 }
        return Int(bytes[position])
    }

    mutating func u16() throws -> Int { try u8() << 8 | u8() }
    mutating func u24() throws -> Int { try u8() << 16 | u8() << 8 | u8() }
    mutating func u32() throws -> Int { try u8() << 24 | u8() << 16 | u8() << 8 | u8() }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining else { throw PageBookError.damaged }
        defer { position += count }
        return Array(bytes[position..<(position + count)])
    }

    /// A string ended by a zero byte.
    mutating func cString() throws -> String {
        guard let end = bytes[position...].firstIndex(of: 0) else { throw PageBookError.damaged }
        defer { position = end + 1 }
        return String(decoding: bytes[position..<end], as: UTF8.self)
    }
}

/// The directory of a multi-page document (DIRM): its files in order, with their kinds, and where they are.
struct DjVuDirectory: Sendable {
    enum Kind: Int, Sendable { case include = 0, page = 1, thumbnails = 2, sharedAnnotations = 3 }

    struct File: Sendable {
        var id: String
        var name: String
        var title: String?
        var kind: Kind
        /// Where the file's FORM starts in a bundled document; nil when it is a file of its own beside the index.
        var offset: Int?
        var size: Int
    }

    var bundled: Bool
    var files: [File]

    init(bundled: Bool, files: [File]) {
        self.bundled = bundled
        self.files = files
    }

    init(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let flags = try reader.u8()
        bundled = flags & 0x80 != 0
        let count = try reader.u16()
        guard count > 0 else { throw PageBookError.empty }
        var offsets: [Int] = []
        if bundled {
            guard reader.remaining >= count * 4 else { throw PageBookError.damaged }
            for _ in 0..<count { offsets.append(try reader.u32()) }
        }
        var rest = ByteReader(try BZZ.decode(try reader.take(reader.remaining), limit: count * 1024 + (1 << 16)))
        var sizes: [Int] = []
        for _ in 0..<count { sizes.append(try rest.u24()) }
        var kinds: [Int] = []
        for _ in 0..<count { kinds.append(try rest.u8()) }
        var files: [File] = []
        for index in 0..<count {
            let id = try rest.cString()
            let flag = kinds[index]
            let name = flag & 0x80 != 0 ? try rest.cString() : id
            let title = flag & 0x40 != 0 ? try rest.cString() : nil
            files.append(File(id: id, name: name, title: title, kind: Kind(rawValue: flag & 0x3f) ?? .include,
                              offset: bundled ? offsets[index] : nil, size: sizes[index]))
        }
        self.files = files
    }

    var pages: [File] { files.filter { $0.kind == .page } }
}
