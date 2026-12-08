import Foundation
import Synchronization

/// One file or folder listed in a 7z archive.
public struct SevenZipEntry: Sendable, Hashable {
    /// Position in the archive's file list.
    public let index: Int
    /// Path inside the archive, with "/" between components.
    public let path: String
    /// Unpacked size in bytes.
    public let size: Int
    public let isDirectory: Bool
    /// CRC32 of the unpacked bytes, when the archive stores one.
    public let crc32: UInt32?
    public let modificationDate: Date?
    /// Windows attributes; the upper 16 bits hold a Unix mode when bit 0x8000 is set.
    public let attributes: UInt32?
    /// The entry's data needs a password.
    public let isEncrypted: Bool

    /// Folder holding the data, or -1 for directories and empty files.
    let folder: Int
    /// Offset of the data inside the folder's unpacked stream.
    let offset: Int

    /// The Unix permission bits, when the archive was made on a Unix system.
    public var unixMode: UInt16? {
        guard let attributes, attributes & 0x8000 != 0 else { return nil }
        return UInt16(truncatingIfNeeded: attributes >> 16)
    }

    public var isSymbolicLink: Bool { (unixMode ?? 0) & 0o170000 == 0o120000 }
}

/// A read-only 7z archive reader; data is decoded on demand and streamed.
/// Supports LZMA, LZMA2, Deflate, BZip2, Copy, BCJ filters and delta. Encrypted archives throw `SevenZipError.encrypted`;
/// PPMd, BCJ2 and Deflate64 throw `.unsupported`.
public final class SevenZipArchive: Sendable {
    public let entries: [SevenZipEntry]
    /// Entry paths in archive order.
    public let names: [String]
    /// More than one file shares a compressed stream.
    public let isSolid: Bool

    private let data: Data
    private let streams: SevenZipStreams
    private let byName: [String: Int]
    private let cursor = Mutex<SevenZipFolderCursor?>(nil)

    /// Maximum unpacked entry size held whole in memory at once.
    public static var maxEntryBytes: Int { FormatSupport.maxEntryBytes }

    public convenience init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Checks the 7z signature without parsing anything else.
    public static func isSevenZip(_ data: Data) -> Bool {
        data.count >= 6 && data.prefix(6).elementsEqual(SevenZipHeaderParser.signature)
    }

    public init(data: Data) throws {
        self.data = data
        guard data.count >= 32, Self.isSevenZip(data) else { throw SevenZipError.notASevenZipArchive }
        let start = [UInt8](data[data.startIndex..<(data.startIndex + 32)])
        guard start[6] == 0 else { throw SevenZipError.unsupported("7z version \(start[6]).\(start[7])") }
        var startReader = SevenZipHeaderReader(Array(start[12..<32]))
        let storedStartCRC = UInt32(start[8]) | UInt32(start[9]) << 8 | UInt32(start[10]) << 16 | UInt32(start[11]) << 24
        guard SevenZipCRC.checksum(Array(start[12..<32])) == storedStartCRC else { throw SevenZipError.damaged("start header checksum") }
        let nextOffset = try startReader.u64()
        let nextSize = try startReader.u64()
        let nextCRC = try startReader.u32()
        guard nextOffset <= UInt64(data.count), nextSize <= UInt64(data.count) - 32,
              32 + Int(nextOffset) + Int(nextSize) <= data.count else { throw SevenZipError.damaged("end header outside the archive") }

        var streams = SevenZipStreams()
        var files: [SevenZipFileRecord] = []
        if nextSize > 0 {
            let headerStart = data.startIndex + 32 + Int(nextOffset)
            var bytes = [UInt8](data[headerStart..<(headerStart + Int(nextSize))])
            guard SevenZipCRC.checksum(bytes) == nextCRC else { throw SevenZipError.damaged("end header checksum") }
            // An encoded header is itself packed; it may even be packed twice.
            for _ in 0..<4 {
                var r = SevenZipHeaderReader(bytes)
                let id = try r.number()
                if id == SevenZipProperty.encodedHeader {
                    let packed = try SevenZipHeaderParser.streams(&r, archiveSize: data.count)
                    guard let folder = packed.folders.first else { throw SevenZipError.damaged("encoded header") }
                    if folder.isEncrypted { throw SevenZipError.encrypted }
                    let headerLimit = min(Self.maxEntryBytes, 64 << 20)
                    guard folder.unpackSize <= headerLimit,
                          folder.unpackSizes.allSatisfy({ $0 >= 0 && $0 <= headerLimit }) else {
                        throw SevenZipError.damaged("encoded header size")
                    }
                    let stream = try SevenZipFolderDecoder.stream(for: folder, packed: packed.packed, data: data)
                    var decoded: [UInt8] = []
                    decoded.reserveCapacity(min(folder.unpackSize, 64 << 10))
                    let chunkSize = min(max(folder.unpackSize, 1), 64 << 10)
                    let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
                    defer { scratch.deallocate() }
                    while decoded.count < folder.unpackSize {
                        let n = try stream.read(scratch, min(chunkSize, folder.unpackSize - decoded.count))
                        guard n > 0 else { throw SevenZipError.damaged("stream ended early") }
                        decoded.append(contentsOf: UnsafeBufferPointer(start: scratch, count: n))
                    }
                    if let crc = folder.crc, CRC32.checksum(decoded) != crc { throw SevenZipError.checksumMismatch("header") }
                    bytes = decoded
                    continue
                }
                guard id == SevenZipProperty.header else { throw SevenZipError.damaged("end header kind \(id)") }
                (streams, files) = try Self.parseHeader(&r, archiveSize: data.count)
                break
            }
        }
        self.streams = streams

        // Attach files to substreams.
        var entries: [SevenZipEntry] = []
        entries.reserveCapacity(files.count)
        var folderIndex = 0
        var inFolder = 0
        var offset = 0
        var substream = 0
        for (i, file) in files.enumerated() {
            let path = file.name.replacingOccurrences(of: "\\", with: "/")
            var folder = -1
            var size = 0
            var crc: UInt32?
            var entryOffset = 0
            if file.hasStream {
                while folderIndex < streams.folders.count, inFolder >= streams.folders[folderIndex].substreamCount {
                    folderIndex += 1
                    inFolder = 0
                    offset = 0
                }
                guard folderIndex < streams.folders.count, substream < streams.substreamSizes.count else {
                    throw SevenZipError.damaged("more files than streams")
                }
                folder = folderIndex
                size = streams.substreamSizes[substream]
                crc = streams.substreamCRCs[substream]
                entryOffset = offset
                offset += size
                inFolder += 1
                substream += 1
            }
            let date = file.modified.map { Date(timeIntervalSince1970: Double($0) / 10_000_000 - 11_644_473_600) }
            entries.append(SevenZipEntry(index: i, path: path, size: size, isDirectory: file.isDirectory, crc32: crc,
                                         modificationDate: date, attributes: file.attributes,
                                         isEncrypted: folder >= 0 && streams.folders[folder].isEncrypted,
                                         folder: folder, offset: entryOffset))
        }
        self.entries = entries
        names = entries.map(\.path)
        var byName: [String: Int] = [:]
        for entry in entries where byName[entry.path] == nil { byName[entry.path] = entry.index }
        self.byName = byName
        isSolid = streams.folders.contains { $0.substreamCount > 1 }
    }

    private static func parseHeader(_ r: inout SevenZipHeaderReader, archiveSize: Int) throws -> (SevenZipStreams, [SevenZipFileRecord]) {
        var streams = SevenZipStreams()
        var files: [SevenZipFileRecord] = []
        while true {
            let id = try r.number()
            switch id {
            case SevenZipProperty.end:
                return (streams, files)
            case SevenZipProperty.archiveProperties:
                while true {
                    let property = try r.number()
                    if property == SevenZipProperty.end { break }
                    try r.skip(r.count(limit: r.remaining))
                }
            case SevenZipProperty.additionalStreams:
                _ = try SevenZipHeaderParser.streams(&r, archiveSize: archiveSize)
            case SevenZipProperty.mainStreams:
                streams = try SevenZipHeaderParser.streams(&r, archiveSize: archiveSize)
            case SevenZipProperty.files:
                files = try SevenZipHeaderParser.files(&r)
            default:
                throw SevenZipError.damaged("header property \(id)")
            }
        }
    }

    // MARK: Lookup

    public func entry(named path: String) -> SevenZipEntry? { byName[path].map { entries[$0] } }

    public func contains(_ path: String) -> Bool { byName[path] != nil }

    /// How many bytes an entry holds once read, or nil when there is no such entry.
    public func size(of path: String) -> Int? { entry(named: path)?.size }

    // MARK: Reading

    /// The whole entry, checked against its CRC.
    public func read(_ path: String) throws -> Data {
        guard let entry = entry(named: path) else { throw SevenZipError.missingEntry(path) }
        return try read(entry)
    }

    /// The whole entry, checked against its CRC. Decodes straight into the result.
    public func read(_ entry: SevenZipEntry) throws -> Data {
        guard entry.size >= 0, entry.size <= Self.maxEntryBytes else {
            throw SevenZipError.unsupported("an entry this large is only streamed")
        }
        guard entry.size > 0 else {
            try decode(entry) { _, _ in }
            return Data()
        }
        // The size is capped above, and Data(count:) gets lazily zeroed pages, so one exact buffer is both
        // safe and cheaper than growing a Data piece by piece.
        var result = Data(count: entry.size)
        try result.withUnsafeMutableBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            try decode(entry) { stream, crc in
                var done = 0
                while done < entry.size {
                    let n = try stream.read(base + done, min(1 << 20, entry.size - done))
                    guard n > 0 else { throw SevenZipError.damaged("\(entry.path) ended early") }
                    crc.update(UnsafeRawBufferPointer(start: base + done, count: n))
                    done += n
                }
            }
        }
        return result
    }

    /// Streams the entry through `body` in chunks of at most `chunkSize` bytes, then checks the CRC.
    public func read(_ entry: SevenZipEntry, chunkSize: Int = 1 << 20,
                     _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard entry.size > 0 else {
            try decode(entry) { _, _ in }
            return
        }
        let size = max(1, min(chunkSize, entry.size))
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        try decode(entry) { stream, crc in
            var left = entry.size
            while left > 0 {
                let n = try stream.read(buffer, min(size, left))
                guard n > 0 else { throw SevenZipError.damaged("\(entry.path) ended early") }
                let chunk = UnsafeRawBufferPointer(start: buffer, count: n)
                crc.update(chunk)
                left -= n
                try body(chunk)
            }
        }
    }

    /// Positions a folder decoder at the entry, lets `consume` read exactly its bytes,
    /// checks the CRC and parks the decoder for the next entry of the same folder.
    private func decode(_ entry: SevenZipEntry, _ consume: (SevenZipInStream, inout SevenZipCRC) throws -> Void) throws {
        guard entry.index >= 0, entry.index < entries.count, entries[entry.index] == entry else { throw SevenZipError.missingEntry(entry.path) }
        guard entry.folder >= 0, entry.size > 0 else { return }
        let folder = streams.folders[entry.folder]
        if folder.isEncrypted { throw SevenZipError.encrypted }
        // Take the shared decoder when it can serve this entry; otherwise start the folder afresh.
        let reusable = cursor.withLock { current -> SevenZipFolderCursor? in
            guard let c = current, c.folder == entry.folder, c.position <= entry.offset else { return nil }
            current = nil
            return c
        }
        let c = try reusable ?? SevenZipFolderCursor(folder: entry.folder,
                                                       stream: SevenZipFolderDecoder.stream(for: folder, packed: streams.packed, data: data))
        try c.stream.skip(entry.offset - c.position)
        var crc = SevenZipCRC()
        try consume(c.stream, &crc)
        if let expected = entry.crc32, crc.value != expected { throw SevenZipError.checksumMismatch(entry.path) }
        c.position = entry.offset + entry.size
        if c.position < folder.unpackSize {
            cursor.withLock { $0 = c }
        }
    }

    /// Writes the entry to `url` without holding it in memory.
    public func extract(_ entry: SevenZipEntry, to url: URL) throws {
        let manager = FileManager.default
        if entry.isDirectory {
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
            return
        }
        let partial = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).partial")
        try? manager.removeItem(at: partial)
        guard manager.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            try read(entry) { chunk in try handle.write(contentsOf: chunk) }
            try handle.close()
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
            try manager.moveItem(at: partial, to: url)
        } catch {
            try? manager.removeItem(at: partial)
            throw error
        }
    }

    /// A pull reader over one entry, for callers that want to stream at their own pace.
    public func reader(for entry: SevenZipEntry) throws -> SevenZipEntryReader {
        guard entry.index < entries.count, entries[entry.index] == entry else { throw SevenZipError.missingEntry(entry.path) }
        guard entry.folder >= 0, entry.size > 0 else { return SevenZipEntryReader(entry: entry, stream: nil) }
        let folder = streams.folders[entry.folder]
        if folder.isEncrypted { throw SevenZipError.encrypted }
        let stream = try SevenZipFolderDecoder.stream(for: folder, packed: streams.packed, data: data)
        try stream.skip(entry.offset)
        return SevenZipEntryReader(entry: entry, stream: stream)
    }

    /// Visits every file with data in archive order, decoding each folder once.
    /// Return false from `body` to stop early.
    public func forEachFile(_ body: (SevenZipEntry, Data) throws -> Bool) throws {
        for entry in entries where !entry.isDirectory {
            guard try body(entry, read(entry)) else { return }
        }
    }

    /// Frees the decoder kept between reads (its dictionary can be tens of megabytes).
    public func releaseCachedDecoder() {
        cursor.withLock { $0 = nil }
    }
}

/// A sequential reader of one entry. Not thread-safe: use from one task at a time.
public final class SevenZipEntryReader {
    public let entry: SevenZipEntry
    private let stream: SevenZipInStream?
    private var left: Int
    private var crc = SevenZipCRC()

    init(entry: SevenZipEntry, stream: SevenZipInStream?) {
        self.entry = entry
        self.stream = stream
        left = stream == nil ? 0 : entry.size
    }

    /// Bytes not read yet.
    public var remaining: Int { left }

    /// Fills `buffer` with up to its size; returns 0 at the end of the entry, after checking the CRC.
    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard left > 0, let stream, let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        let n = try stream.read(base.assumingMemoryBound(to: UInt8.self), min(buffer.count, left))
        guard n > 0 else { throw SevenZipError.damaged("\(entry.path) ended early") }
        crc.update(UnsafeRawBufferPointer(start: base, count: n))
        left -= n
        if left == 0, let expected = entry.crc32, crc.value != expected { throw SevenZipError.checksumMismatch(entry.path) }
        return n
    }

    /// Up to `maxLength` bytes; empty at the end of the entry.
    public func read(upTo maxLength: Int = 1 << 16) throws -> Data {
        var data = Data(count: min(maxLength, left))
        guard !data.isEmpty else { return data }
        let n = try data.withUnsafeMutableBytes { try read(into: $0) }
        data.count = n
        return data
    }
}

/// A folder decoder parked between reads.
final class SevenZipFolderCursor: @unchecked Sendable {
    // Only ever used by the one reader that took it out of the archive's mutex.
    let folder: Int
    let stream: SevenZipInStream
    var position = 0

    init(folder: Int, stream: SevenZipInStream) {
        self.folder = folder
        self.stream = stream
    }
}

/// Builds the decoder chain of a folder.
enum SevenZipFolderDecoder {
    static func stream(for folder: SevenZipFolder, packed: [Range<Int>], data: Data) throws -> SevenZipInStream {
        guard let main = folder.mainOutput else { throw SevenZipError.damaged("folder without a result") }
        if folder.isEncrypted { throw SevenZipError.encrypted }
        var depth = 0
        return try output(main, folder: folder, packed: packed, data: data, depth: &depth)
    }

    private static func output(_ index: Int, folder: SevenZipFolder, packed: [Range<Int>], data: Data, depth: inout Int) throws -> SevenZipInStream {
        depth += 1
        guard depth <= 32 else { throw SevenZipError.damaged("folder coder loop") }
        // Find the coder that owns output `index`, and its first input.
        var firstIn = 0
        var firstOut = 0
        var coderIndex = -1
        for (i, coder) in folder.coders.enumerated() {
            if index < firstOut + coder.outStreams {
                coderIndex = i
                break
            }
            firstIn += coder.inStreams
            firstOut += coder.outStreams
        }
        guard coderIndex >= 0 else { throw SevenZipError.damaged("folder stream index") }
        let coder = folder.coders[coderIndex]
        guard coder.outStreams == 1 else { throw SevenZipError.unsupported(SevenZipMethod.name(coder.method)) }
        guard index < folder.unpackSizes.count else { throw SevenZipError.damaged("folder sizes") }
        let size = folder.unpackSizes[index]

        func input(_ k: Int) throws -> SevenZipInStream {
            let streamIndex = firstIn + k
            if let pair = folder.bindPairs.first(where: { $0.input == streamIndex }) {
                return try output(pair.output, folder: folder, packed: packed, data: data, depth: &depth)
            }
            guard let slot = folder.packedStreams.firstIndex(of: streamIndex),
                  folder.firstPackedStream + slot < packed.count else { throw SevenZipError.damaged("folder packed stream") }
            return SevenZipPackedSource(data: data, range: packed[folder.firstPackedStream + slot])
        }

        switch coder.method {
        case SevenZipMethod.aes:
            throw SevenZipError.encrypted
        case SevenZipMethod.copy:
            return SevenZipCopyStream(try input(0), size: size)
        case SevenZipMethod.lzma:
            return try LZMAStream(input(0), properties: coder.properties, size: size)
        case SevenZipMethod.lzma2:
            return try LZMA2Stream(input(0), properties: coder.properties, size: size)
        case SevenZipMethod.deflate:
            return try SevenZipDeflateStream(input(0), size: size)
        case SevenZipMethod.bzip2:
            return BZip2Stream(try input(0), size: size)
        case SevenZipMethod.delta:
            return SevenZipCopyStream(DeltaFilterStream(try input(0), properties: coder.properties), size: size)
        case SevenZipMethod.x86, SevenZipMethod.bcjX86:
            return try filter(.x86, input(0), coder, size)
        case SevenZipMethod.powerPC, SevenZipMethod.bcjPowerPC:
            return try filter(.powerPC, input(0), coder, size)
        case SevenZipMethod.arm, SevenZipMethod.bcjARM:
            return try filter(.arm, input(0), coder, size)
        case SevenZipMethod.armThumb, SevenZipMethod.bcjARMThumb:
            return try filter(.armThumb, input(0), coder, size)
        case SevenZipMethod.arm64:
            return try filter(.arm64, input(0), coder, size)
        case SevenZipMethod.sparc, SevenZipMethod.bcjSPARC:
            return try filter(.sparc, input(0), coder, size)
        default:
            throw SevenZipError.unsupported(SevenZipMethod.name(coder.method))
        }
    }

    private static func filter(_ kind: BranchFilterKind, _ source: SevenZipInStream, _ coder: SevenZipCoder, _ size: Int) throws -> SevenZipInStream {
        SevenZipCopyStream(try BranchFilterStream(source, kind: kind, properties: coder.properties), size: size)
    }
}
