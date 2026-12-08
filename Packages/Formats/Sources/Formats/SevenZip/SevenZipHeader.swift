import Foundation

// The 7z container, read from the format description in the public-domain
// LZMA SDK (7zFormat.txt): a 32-byte signature header points at the end header,
// which describes packed streams, folders (coder chains), substreams and files.

/// One coder of a folder.
struct SevenZipCoder: Sendable {
    var method: UInt64
    var inStreams: Int
    var outStreams: Int
    var properties: [UInt8]
}

/// A folder: a graph of coders that turns one or more packed streams into one unpacked stream.
struct SevenZipFolder: Sendable {
    var coders: [SevenZipCoder] = []
    /// (coder input stream, coder output stream) bindings.
    var bindPairs: [(input: Int, output: Int)] = []
    /// Coder input streams fed straight from packed streams, in packed-stream order.
    var packedStreams: [Int] = []
    /// Size of every coder output stream.
    var unpackSizes: [Int] = []
    var crc: UInt32?
    /// Index of this folder's first packed stream in the archive.
    var firstPackedStream = 0
    /// How many files' data this folder holds.
    var substreamCount = 1

    /// The output stream not bound to any coder input: the folder's result.
    var mainOutput: Int? {
        let total = coders.reduce(0) { $0 + $1.outStreams }
        return (0..<total).first { out in !bindPairs.contains { $0.output == out } }
    }

    var unpackSize: Int {
        guard let main = mainOutput, main < unpackSizes.count else { return 0 }
        return unpackSizes[main]
    }

    var isEncrypted: Bool { coders.contains { $0.method == SevenZipMethod.aes } }
}

enum SevenZipMethod {
    static let copy: UInt64 = 0x00
    static let delta: UInt64 = 0x03
    static let x86: UInt64 = 0x04
    static let powerPC: UInt64 = 0x05
    static let ia64: UInt64 = 0x06
    static let arm: UInt64 = 0x07
    static let armThumb: UInt64 = 0x08
    static let sparc: UInt64 = 0x09
    static let arm64: UInt64 = 0x0A
    static let riscv: UInt64 = 0x0B
    static let lzma2: UInt64 = 0x21
    static let lzma: UInt64 = 0x03_0101
    static let ppmd: UInt64 = 0x03_0401
    static let bcjX86: UInt64 = 0x0303_0103
    static let bcj2: UInt64 = 0x0303_011B
    static let bcjPowerPC: UInt64 = 0x0303_0205
    static let bcjIA64: UInt64 = 0x0303_0401
    static let bcjARM: UInt64 = 0x0303_0501
    static let bcjARMThumb: UInt64 = 0x0303_0701
    static let bcjSPARC: UInt64 = 0x0303_0805
    static let deflate: UInt64 = 0x04_0108
    static let deflate64: UInt64 = 0x04_0109
    static let bzip2: UInt64 = 0x04_0202
    static let aes: UInt64 = 0x06F1_0701

    static func name(_ id: UInt64) -> String {
        switch id {
        case ppmd: "PPMd"
        case bcj2: "BCJ2"
        case deflate64: "Deflate64"
        case ia64, bcjIA64: "IA-64 filter"
        case riscv: "RISC-V filter"
        default: String(format: "method %llX", id)
        }
    }
}

/// Packed streams, folders and how folders split into files.
struct SevenZipStreams: Sendable {
    /// Absolute byte ranges of the packed streams.
    var packed: [Range<Int>] = []
    var folders: [SevenZipFolder] = []
    /// Per substream (one per file with data), in order: size and CRC.
    var substreamSizes: [Int] = []
    var substreamCRCs: [UInt32?] = []
}

/// A raw file record from the files block.
struct SevenZipFileRecord: Sendable {
    var name = ""
    var hasStream = true
    var isDirectory = false
    var isAnti = false
    var modified: UInt64?
    var attributes: UInt32?
}

enum SevenZipProperty {
    static let end: UInt64 = 0x00
    static let header: UInt64 = 0x01
    static let archiveProperties: UInt64 = 0x02
    static let additionalStreams: UInt64 = 0x03
    static let mainStreams: UInt64 = 0x04
    static let files: UInt64 = 0x05
    static let packInfo: UInt64 = 0x06
    static let unpackInfo: UInt64 = 0x07
    static let substreamsInfo: UInt64 = 0x08
    static let size: UInt64 = 0x09
    static let crc: UInt64 = 0x0A
    static let folder: UInt64 = 0x0B
    static let codersUnpackSize: UInt64 = 0x0C
    static let unpackStreamCount: UInt64 = 0x0D
    static let emptyStream: UInt64 = 0x0E
    static let emptyFile: UInt64 = 0x0F
    static let anti: UInt64 = 0x10
    static let name: UInt64 = 0x11
    static let modified: UInt64 = 0x14
    static let attributes: UInt64 = 0x15
    static let encodedHeader: UInt64 = 0x17
    static let dummy: UInt64 = 0x19
}

/// A bounds-checked reader over header bytes.
struct SevenZipHeaderReader {
    let bytes: [UInt8]
    var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - position }

    mutating func byte() throws -> UInt8 {
        guard position < bytes.count else { throw SevenZipError.damaged("header ended early") }
        defer { position += 1 }
        return bytes[position]
    }

    /// The 7z variable-length number: leading one bits of the first byte say how many bytes follow.
    mutating func number() throws -> UInt64 {
        let first = try byte()
        var mask: UInt8 = 0x80
        var value: UInt64 = 0
        for i in 0..<8 {
            if first & mask == 0 {
                let high = UInt64(first & (mask &- 1))
                return value | high << (8 * UInt64(i))
            }
            value |= UInt64(try byte()) << (8 * UInt64(i))
            mask >>= 1
        }
        return value
    }

    /// A number that must fit an Int and not exceed `limit`.
    mutating func count(limit: Int) throws -> Int {
        let value = try number()
        guard value <= UInt64(limit) else { throw SevenZipError.damaged("header count") }
        return Int(value)
    }

    mutating func size() throws -> Int {
        let value = try number()
        // Cap unpacked/stream sizes so sums fit safely in Int on both 32-bit and 64-bit platforms.
        let maxAllowed = min(UInt64(Int.max / 4), UInt64(1) << 40)
        guard value <= maxAllowed, let exact = Int(exactly: value) else { throw SevenZipError.damaged("header size") }
        return exact
    }

    mutating func u32() throws -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value |= UInt32(try byte()) << (8 * UInt32(i)) }
        return value
    }

    mutating func u64() throws -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(try byte()) << (8 * UInt64(i)) }
        return value
    }

    mutating func bytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, n <= remaining else { throw SevenZipError.damaged("header ended early") }
        defer { position += n }
        return Array(bytes[position..<(position + n)])
    }

    mutating func skip(_ n: Int) throws {
        guard n >= 0, n <= remaining else { throw SevenZipError.damaged("header ended early") }
        position += n
    }

    /// Bits, most significant first in each byte.
    mutating func bitVector(_ n: Int) throws -> [Bool] {
        guard n <= remaining * 8 else { throw SevenZipError.damaged("header bit vector") }
        var result = [Bool](repeating: false, count: n)
        var current: UInt8 = 0
        for i in 0..<n {
            if i % 8 == 0 { current = try byte() }
            result[i] = current & (0x80 >> UInt8(i % 8)) != 0
        }
        return result
    }

    /// An "all defined" byte, then a bit vector when not all are.
    mutating func definedVector(_ n: Int) throws -> [Bool] {
        let all = try byte()
        return all != 0 ? [Bool](repeating: true, count: n) : try bitVector(n)
    }

    mutating func digests(_ n: Int) throws -> [UInt32?] {
        let defined = try definedVector(n)
        return try defined.map { try $0 ? u32() : nil }
    }

    mutating func expect(_ id: UInt64) throws {
        guard try number() == id else { throw SevenZipError.damaged("header property \(id) expected") }
    }
}

enum SevenZipHeaderParser {
    static let signature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]

    /// Reads the streams block (pack info, folders, substreams).
    static func streams(_ r: inout SevenZipHeaderReader, archiveSize: Int) throws -> SevenZipStreams {
        var result = SevenZipStreams()
        var packPosition = 0
        var packSizes: [Int] = []
        var substreamCounts: [Int]?
        var substreamSizes: [Int]?
        var substreamCRCs: [UInt32?]?
        while true {
            let id = try r.number()
            switch id {
            case SevenZipProperty.end:
                // Lay out packed streams after the 32-byte signature header.
                var offset = 32 + packPosition
                for size in packSizes {
                    guard offset <= archiveSize, size <= archiveSize - offset else { throw SevenZipError.damaged("packed stream outside the archive") }
                    result.packed.append(offset..<(offset + size))
                    offset += size
                }
                try finishSubstreams(&result, counts: substreamCounts, sizes: substreamSizes, crcs: substreamCRCs)
                return result
            case SevenZipProperty.packInfo:
                packPosition = try r.size()
                let count = try r.count(limit: r.remaining)
                while true {
                    let sub = try r.number()
                    if sub == SevenZipProperty.end { break }
                    if sub == SevenZipProperty.size {
                        packSizes = try (0..<count).map { _ in try r.size() }
                    } else if sub == SevenZipProperty.crc {
                        _ = try r.digests(count)
                    } else {
                        try r.skip(r.count(limit: r.remaining))
                    }
                }
                if packSizes.count != count { packSizes = [Int](repeating: 0, count: count) }
            case SevenZipProperty.unpackInfo:
                try r.expect(SevenZipProperty.folder)
                let count = try r.count(limit: r.remaining)
                guard try r.byte() == 0 else { throw SevenZipError.unsupported("external folders") }
                var folders: [SevenZipFolder] = []
                var nextPacked = 0
                for _ in 0..<count {
                    var folder = try self.folder(&r)
                    folder.firstPackedStream = nextPacked
                    nextPacked += folder.packedStreams.count
                    folders.append(folder)
                }
                try r.expect(SevenZipProperty.codersUnpackSize)
                for i in folders.indices {
                    let outputs = folders[i].coders.reduce(0) { $0 + $1.outStreams }
                    folders[i].unpackSizes = try (0..<outputs).map { _ in try r.size() }
                }
                while true {
                    let sub = try r.number()
                    if sub == SevenZipProperty.end { break }
                    if sub == SevenZipProperty.crc {
                        let crcs = try r.digests(folders.count)
                        for i in folders.indices { folders[i].crc = crcs[i] }
                    } else {
                        try r.skip(r.count(limit: r.remaining))
                    }
                }
                result.folders = folders
            case SevenZipProperty.substreamsInfo:
                let folders = result.folders
                var counts = [Int](repeating: 1, count: folders.count)
                var id = try r.number()
                if id == SevenZipProperty.unpackStreamCount {
                    counts = try folders.map { _ in try r.count(limit: 1 << 26) }
                    id = try r.number()
                }
                var sizes: [Int] = []
                for (i, folder) in folders.enumerated() where counts[i] > 0 {
                    var sum = 0
                    if id == SevenZipProperty.size {
                        for _ in 1..<counts[i] {
                            let size = try r.size()
                            let (nextSum, overflow) = sum.addingReportingOverflow(size)
                            guard !overflow, nextSum <= folder.unpackSize else { throw SevenZipError.damaged("substream sizes") }
                            sum = nextSum
                            sizes.append(size)
                        }
                    }
                    guard sum <= folder.unpackSize else { throw SevenZipError.damaged("substream sizes") }
                    if id == SevenZipProperty.size || counts[i] == 1 {
                        sizes.append(folder.unpackSize - sum)
                    } else {
                        throw SevenZipError.damaged("substream sizes missing")
                    }
                }
                if id == SevenZipProperty.size { id = try r.number() }
                // CRCs: folders with one substream and a folder CRC already have theirs.
                var crcs: [UInt32?] = []
                var unknown = 0
                for (i, folder) in folders.enumerated() where !(counts[i] == 1 && folder.crc != nil) { unknown += counts[i] }
                var listed: [UInt32?] = []
                while id != SevenZipProperty.end {
                    if id == SevenZipProperty.crc {
                        listed = try r.digests(unknown)
                    } else {
                        try r.skip(r.count(limit: r.remaining))
                    }
                    id = try r.number()
                }
                var next = 0
                for (i, folder) in folders.enumerated() {
                    if counts[i] == 1, let crc = folder.crc {
                        crcs.append(crc)
                    } else {
                        for _ in 0..<counts[i] {
                            crcs.append(next < listed.count ? listed[next] : nil)
                            next += 1
                        }
                    }
                }
                substreamCounts = counts
                substreamSizes = sizes
                substreamCRCs = crcs
            default:
                throw SevenZipError.damaged("streams property \(id)")
            }
        }
    }

    /// Without a substreams block each folder holds exactly one file.
    private static func finishSubstreams(_ result: inout SevenZipStreams, counts: [Int]?, sizes: [Int]?, crcs: [UInt32?]?) throws {
        if let counts, let sizes, let crcs {
            for i in result.folders.indices { result.folders[i].substreamCount = counts[i] }
            result.substreamSizes = sizes
            result.substreamCRCs = crcs
        } else {
            for i in result.folders.indices { result.folders[i].substreamCount = 1 }
            result.substreamSizes = result.folders.map(\.unpackSize)
            result.substreamCRCs = result.folders.map(\.crc)
        }
        for folder in result.folders {
            guard folder.firstPackedStream + folder.packedStreams.count <= result.packed.count else {
                throw SevenZipError.damaged("folder packed streams")
            }
        }
    }

    private static func folder(_ r: inout SevenZipHeaderReader) throws -> SevenZipFolder {
        var folder = SevenZipFolder()
        let coderCount = try r.count(limit: 64)
        guard coderCount > 0 else { throw SevenZipError.damaged("folder without coders") }
        var totalIn = 0
        var totalOut = 0
        for _ in 0..<coderCount {
            let flags = try r.byte()
            guard flags & 0x80 == 0 else { throw SevenZipError.unsupported("alternative coder methods") }
            let idSize = Int(flags & 0x0F)
            guard idSize <= 8 else { throw SevenZipError.damaged("coder id") }
            var method: UInt64 = 0
            for b in try r.bytes(idSize) { method = method << 8 | UInt64(b) }
            var inStreams = 1
            var outStreams = 1
            if flags & 0x10 != 0 {
                inStreams = try r.count(limit: 64)
                outStreams = try r.count(limit: 64)
            }
            var properties: [UInt8] = []
            if flags & 0x20 != 0 { properties = try r.bytes(r.count(limit: r.remaining)) }
            folder.coders.append(SevenZipCoder(method: method, inStreams: inStreams, outStreams: outStreams, properties: properties))
            totalIn += inStreams
            totalOut += outStreams
        }
        guard totalOut >= 1 else { throw SevenZipError.damaged("folder outputs") }
        for _ in 0..<(totalOut - 1) {
            let input = try r.count(limit: totalIn - 1)
            let output = try r.count(limit: totalOut - 1)
            folder.bindPairs.append((input, output))
        }
        guard totalIn >= folder.bindPairs.count else { throw SevenZipError.damaged("folder bindings") }
        let packedCount = totalIn - folder.bindPairs.count
        if packedCount == 1 {
            guard let free = (0..<totalIn).first(where: { i in !folder.bindPairs.contains { $0.input == i } }) else {
                throw SevenZipError.damaged("folder packed stream")
            }
            folder.packedStreams = [free]
        } else {
            folder.packedStreams = try (0..<packedCount).map { _ in try r.count(limit: totalIn - 1) }
        }
        guard folder.mainOutput != nil else { throw SevenZipError.damaged("folder without a result") }
        return folder
    }

    /// Reads the files block.
    static func files(_ r: inout SevenZipHeaderReader) throws -> [SevenZipFileRecord] {
        let count = try r.count(limit: r.remaining * 8 + 8)
        var files = [SevenZipFileRecord](repeating: SevenZipFileRecord(), count: count)
        var emptyStreams: [Bool] = []
        var emptyFiles: [Bool] = []
        var anti: [Bool] = []
        while true {
            let id = try r.number()
            if id == SevenZipProperty.end { break }
            let size = try r.count(limit: r.remaining)
            let start = r.position
            switch id {
            case SevenZipProperty.emptyStream:
                emptyStreams = try r.bitVector(count)
            case SevenZipProperty.emptyFile:
                emptyFiles = try r.bitVector(emptyStreams.filter { $0 }.count)
            case SevenZipProperty.anti:
                anti = try r.bitVector(emptyStreams.filter { $0 }.count)
            case SevenZipProperty.name:
                guard try r.byte() == 0 else { throw SevenZipError.unsupported("external names") }
                var units: [UInt16] = []
                var index = 0
                let end = start + size
                while r.position + 1 < end, index < count {
                    let unit = UInt16(try r.byte()) | UInt16(try r.byte()) << 8
                    if unit == 0 {
                        files[index].name = String(decoding: units, as: UTF16.self)
                        units.removeAll(keepingCapacity: true)
                        index += 1
                    } else {
                        units.append(unit)
                    }
                }
            case SevenZipProperty.modified:
                let defined = try r.definedVector(count)
                guard try r.byte() == 0 else { throw SevenZipError.unsupported("external times") }
                for i in 0..<count where defined[i] { files[i].modified = try r.u64() }
            case SevenZipProperty.attributes:
                let defined = try r.definedVector(count)
                guard try r.byte() == 0 else { throw SevenZipError.unsupported("external attributes") }
                for i in 0..<count where defined[i] { files[i].attributes = try r.u32() }
            default:
                break
            }
            guard r.position <= start + size else { throw SevenZipError.damaged("files property \(id)") }
            r.position = start + size
        }
        var emptyIndex = 0
        for i in 0..<count {
            let empty = i < emptyStreams.count && emptyStreams[i]
            files[i].hasStream = !empty
            if empty {
                let isFile = emptyIndex < emptyFiles.count && emptyFiles[emptyIndex]
                files[i].isDirectory = !isFile
                files[i].isAnti = emptyIndex < anti.count && anti[emptyIndex]
                emptyIndex += 1
            }
            if let attributes = files[i].attributes, attributes & 0x10 != 0 { files[i].isDirectory = true }
        }
        return files
    }
}
