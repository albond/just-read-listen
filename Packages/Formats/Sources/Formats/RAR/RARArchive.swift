import Foundation

/// A read-only RAR archive reader for RAR 1.5-4.x and RAR 5.0+ archives: listing, extraction (stored, LZ, PPMd, filters,
/// solid and multi-volume) and CRC-32 / BLAKE2sp checks. Encryption and RAR 1.5 compression are not handled.
public struct RARArchive: Sendable {
    public enum Format: String, Sendable { case rar4, rar5 }

    public struct Entry: Sendable, Hashable {
        public let name: String
        /// Unpacked size in bytes; -1 when the archive does not record it.
        public let size: Int
        public let packedSize: Int
        public let isDirectory: Bool
        /// A symbolic link or Windows junction; reading it returns the target path.
        public let isSymbolicLink: Bool
        /// RAR 5 only: the target of a symbolic link, hard link or file copy. Reading a hard
        /// link or file copy returns the target entry's data.
        public let linkTarget: String?
        public let isEncrypted: Bool
        /// The entry continues the previous entry's compression stream.
        public let isSolid: Bool
        public let isStored: Bool
        public let modified: Date?
        public let crc32: UInt32?
        /// False when part of the entry lives in a volume that was not found.
        public let isComplete: Bool
        let recordIndex: Int
    }

    struct Segment: Sendable {
        var volume: Int
        var offset: Int
        var length: Int
    }

    struct Record: Sendable {
        var part: RARFilePart
        var segments: [Segment]
        var crc: UInt32?
        var blake2: [UInt8]?
        var awaitingNext: Bool
        var missingStart: Bool
        var packedSize: Int { segments.reduce(0) { $0 + $1.length } }
        var isComplete: Bool { !awaitingNext && !missingStart }
    }

    public let format: Format
    public let entries: [Entry]
    /// The archive-wide solid flag (entries carry their own).
    public let isSolid: Bool
    public let volumeCount: Int
    private let volumes: [Data]
    private let records: [Record]
    private let byName: [String: Int]
    private let cache = RARSessionCache()

    /// Entry names in archive order, directories included.
    public var names: [String] { entries.map(\.name) }

    /// Opens an archive file. When it is the first volume of a set, the following volumes are
    /// looked up next to it (name.part2.rar... or name.r00, name.r01...).
    public init(url: URL) throws {
        let first = try Data(contentsOf: url, options: .mappedIfSafe)
        let info = try RARHeaderParser.parse(first)
        var datas = [first]
        var infos = [info]
        if info.isVolume {
            var current = url
            while infos[infos.count - 1].hasNextVolume, datas.count < 1000,
                  let nextName = Self.nextVolumeName(current.lastPathComponent) {
                let next = current.deletingLastPathComponent().appendingPathComponent(nextName)
                guard let data = try? Data(contentsOf: next, options: .mappedIfSafe),
                      let nextInfo = try? RARHeaderParser.parse(data), nextInfo.isRAR5 == info.isRAR5 else { break }
                datas.append(data)
                infos.append(nextInfo)
                current = next
            }
        }
        self.init(infos: infos, volumes: datas)
    }

    /// Opens an explicit list of volumes, first volume first.
    public init(volumes urls: [URL]) throws {
        let datas = try urls.map { try Data(contentsOf: $0, options: .mappedIfSafe) }
        try self.init(volumeData: datas)
    }

    public init(data: Data) throws {
        try self.init(volumeData: [data])
    }

    public init(volumeData: [Data]) throws {
        try self.init(volumeData: volumeData, verifyChecksums: true)
    }

    /// Tests turn header checksums off to push deliberately broken data through the decoders.
    init(volumeData: [Data], verifyChecksums: Bool) throws {
        guard !volumeData.isEmpty else { throw RARError.notARARArchive }
        let infos = try volumeData.map { try RARHeaderParser.parse($0, verifyChecksums: verifyChecksums) }
        guard infos.allSatisfy({ $0.isRAR5 == infos[0].isRAR5 }) else { throw RARError.damaged("mixed RAR 4 and RAR 5 volumes") }
        self.init(infos: infos, volumes: volumeData)
    }

    private init(infos: [RARVolumeInfo], volumes: [Data]) {
        var records: [Record] = []
        for (v, info) in infos.enumerated() {
            for part in info.parts {
                let available = max(0, min(part.packedSize, volumes[v].count - part.dataOffset))
                let segment = Segment(volume: v, offset: part.dataOffset, length: available)
                if part.splitBefore, let last = records.indices.last, records[last].awaitingNext,
                   records[last].part.name == part.name {
                    records[last].segments.append(segment)
                    records[last].crc = part.crc
                    records[last].blake2 = part.blake2
                    records[last].awaitingNext = part.splitAfter
                } else {
                    records.append(Record(part: part, segments: [segment], crc: part.crc, blake2: part.blake2,
                                          awaitingNext: part.splitAfter, missingStart: part.splitBefore))
                }
            }
        }
        var entries: [Entry] = []
        var byName: [String: Int] = [:]
        for (i, record) in records.enumerated() {
            let p = record.part
            let size = p.unpackedSize >= 0 ? p.unpackedSize : (p.method == 0 ? record.packedSize : -1)
            entries.append(Entry(name: p.name, size: size, packedSize: record.packedSize,
                                 isDirectory: p.isDirectory, isSymbolicLink: p.isSymbolicLink, linkTarget: p.linkTarget,
                                 isEncrypted: p.isEncrypted, isSolid: p.isSolid, isStored: p.method == 0,
                                 modified: p.modified, crc32: record.crc, isComplete: record.isComplete, recordIndex: i))
            if byName[p.name] == nil { byName[p.name] = i }
        }
        format = infos[0].isRAR5 ? .rar5 : .rar4
        isSolid = infos[0].isSolid
        volumeCount = volumes.count
        self.volumes = volumes
        self.records = records
        self.entries = entries
        self.byName = byName
    }

    /// Frees the decoder kept between reads (its window and model can be tens of megabytes).
    /// Reading again simply starts a new one.
    public func releaseMemory() { cache.clear() }

    // MARK: Lookup

    public func entry(named name: String) -> Entry? { byName[name].map { entries[$0] } }
    public func contains(_ name: String) -> Bool { byName[name] != nil }
    public func size(of name: String) -> Int? { byName[name].map { entries[$0].size } }

    // MARK: Reading

    public func read(_ name: String) throws -> Data {
        guard let i = byName[name] else { throw RARError.missingEntry(name) }
        return try read(entries[i])
    }

    /// The whole entry, checksum verified.
    public func read(_ entry: Entry) throws -> Data {
        let size = try expectedSize(entry)
        let output = RAROutput(collecting: size < 0 ? Int.max : size)
        try decode(entry.recordIndex, output, partial: false, depth: 0)
        return output.takeData()
    }

    /// At most the first `length` bytes of an entry; decoding stops as soon as they are ready.
    public func read(_ entry: Entry, prefix length: Int) throws -> Data {
        let size = try expectedSize(entry)
        if size >= 0 && length >= size { return try read(entry) }
        let output = RAROutput(collecting: max(0, length))
        try decode(entry.recordIndex, output, partial: true, depth: 0)
        return output.takeData()
    }

    /// Streams an entry in chunks of up to a few megabytes. Return false from `body` to stop.
    /// The checksum is verified after the last chunk.
    public func extract(_ entry: Entry, _ body: (UnsafeRawBufferPointer) throws -> Bool) throws {
        let size = try expectedSize(entry)
        try withoutActuallyEscaping(body) { body in
            let output = RAROutput(streaming: size < 0 ? Int.max : size, handler: body)
            do {
                try decode(entry.recordIndex, output, partial: false, depth: 0)
            } catch is RARStopSignal {
                return
            }
        }
    }

    private func expectedSize(_ entry: Entry) throws -> Int {
        guard entry.recordIndex < records.count, records[entry.recordIndex].part.name == entry.name else {
            throw RARError.missingEntry(entry.name)
        }
        return entry.size
    }

    private func isCompressed(_ i: Int) -> Bool {
        let r = records[i]
        return !r.part.isDirectory && r.part.method != 0 && r.part.redirection == 0 && r.packedSize > 0
    }

    private func decode(_ i: Int, _ output: RAROutput, partial: Bool, depth: Int) throws {
        let record = records[i]
        let part = record.part
        if part.isEncrypted { throw RARError.encrypted(part.name) }
        if part.redirection == 4 || part.redirection == 5 {
            guard depth < 8, let target = part.linkTarget, let t = byName[target], t != i else {
                throw RARError.damaged("\(part.name) links to a missing entry")
            }
            try decode(t, output, partial: partial, depth: depth + 1)
            return
        }
        if part.isDirectory || output.limit == 0 { return }
        guard record.isComplete else { throw RARError.missingVolume(part.name) }
        if part.isSymbolicLink, record.packedSize == 0, let target = part.linkTarget {
            // RAR 5 keeps the target in the header; hand it out like RAR 4's link data.
            let bytes = Array(target.utf8)
            try bytes.withUnsafeBufferPointer { try output.write($0.baseAddress!, $0.count) }
            if !partial, output.kept != output.limit { throw RARError.damaged("\(part.name) link target") }
            return
        }

        if !partial, record.blake2 != nil { output.blake2 = RARBlake2sp() }
        if part.method == 0 {
            try withPackedData(record) { bytes in
                var offset = 0
                while offset < bytes.count && !output.isFull {
                    let n = min(1 << 22, bytes.count - offset)
                    try output.write(bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + offset, n)
                    offset += n
                }
            }
        } else {
            try decodeCompressed(i, output, partial: partial)
        }
        if !partial && !output.stopped {
            if output.limit != Int.max {
                guard output.kept == output.limit else { throw RARError.damaged("\(part.name) ends early") }
            }
            if let crc = record.crc, output.crc != crc { throw RARError.checksumMismatch(part.name) }
            if let expected = record.blake2, output.blake2?.finish() != expected {
                throw RARError.checksumMismatch(part.name)
            }
        }
    }

    private func decodeCompressed(_ i: Int, _ output: RAROutput, partial: Bool) throws {
        let kind = try decoderKind(records[i].part)
        // The solid group: back to the last non-solid compressed entry, forward while solid.
        var start = i
        while records[start].part.isSolid {
            var j = start - 1
            while j >= 0 && !isCompressed(j) { j -= 1 }
            if j < 0 { break }
            start = j
        }
        var end = i
        var j = i + 1
        while j < records.count {
            if isCompressed(j) {
                guard records[j].part.isSolid else { break }
                end = j
            }
            j += 1
        }

        let session: RARSession
        if let cached = cache.take(groupStart: start, upTo: i) {
            session = cached
        } else {
            var total: Int64 = 0, dictionary: Int64 = 0
            let totalCap = Int64(1) << 50
            let unknownAdd = Int64(1) << 40
            for k in start...end where isCompressed(k) {
                // An unknown size rules out a window smaller than the dictionary.
                let size = Int64(records[k].part.unpackedSize)
                total = min(totalCap, total + (size < 0 ? unknownAdd : min(size, totalCap)))
                dictionary = max(dictionary, Int64(records[k].part.dictionarySize))
            }
            let windowSize = try Self.windowSize(total: total, dictionary: dictionary, kind: kind)
            // An idle decoder with a large enough window starts the new stream without
            // allocating (and zero-filling) its buffers again.
            if let idle = cache.takeIdle(kind: kind, windowSize: windowSize) {
                idle.restart(at: start)
                session = idle
            } else {
                session = try RARSession(kind: kind, groupStart: start, windowSize: windowSize)
            }
        }

        var k = session.next
        var reusable = true
        while k <= i {
            defer { k += 1 }
            guard isCompressed(k) else { continue }
            let record = records[k]
            guard record.isComplete else { throw RARError.missingVolume(record.part.name) }
            if record.part.isEncrypted { throw RARError.encrypted(record.part.name) }
            guard try decoderKind(record.part) == kind else { throw RARError.unsupported("mixed compression versions in one solid stream") }
            let isTarget = k == i
            let out = isTarget ? output : RAROutput(discarding: record.part.unpackedSize)
            do {
                try withPackedData(record) { bytes in
                    try session.unpack(bytes, solid: k != start, record: record.part, output: out,
                                       stopWhenFull: isTarget && (partial || output.limit < record.part.unpackedSize))
                }
            } catch is RARStopSignal {
                guard isTarget else { throw RARError.damaged("solid stream") }
                reusable = false
            } catch let error as RARError {
                // Trailing garbage after a complete, intact entry is not worth failing over.
                guard isTarget, out.kept == out.limit, record.crc == nil || out.crc == record.crc else { throw error }
                reusable = false
            }
        }
        if reusable {
            session.next = i + 1
            cache.store(session)
        }
    }

    private func decoderKind(_ part: RARFilePart) throws -> RARSession.Kind {
        if format == .rar5 {
            switch part.version {
            case 0: return .rar5
            case 1: return .rar7
            default: throw RARError.unsupported("RAR 5 algorithm version \(part.version)")
            }
        }
        switch part.version {
        case 29, 36: return .rar29
        case 20, 26: return .rar20
        case 15: throw RARError.unsupported("RAR 1.5 compression")
        default: throw RARError.unsupported("RAR unpack version \(part.version)")
        }
    }

    private static func windowSize(total: Int64, dictionary: Int64, kind: RARSession.Kind) throws -> Int {
        func powerOfTwo(_ n: Int64) -> Int64 {
            var size: Int64 = 0x10000
            while size < n && size < (Int64(1) << 40) { size <<= 1 }
            return size
        }
        // A window holding the whole group never wraps over unwritten data; otherwise the
        // dictionary, but at least twice the largest filter block.
        let floor: Int64
        switch kind {
        case .rar5, .rar7: floor = 0x80_0000
        case .rar29: floor = 0x10_0000
        case .rar20: floor = 0x10000
        }
        let whole = powerOfTwo(total + 0x4000)
        let dict = powerOfTwo(max(dictionary, floor))
        let size = min(whole, dict)
        let maxWindow: Int64 = Int.bitWidth >= 64 ? (Int64(1) << 31) : (Int64(1) << 28)
        guard size <= maxWindow, let result = Int(exactly: size) else {
            throw RARError.unsupported("a dictionary of \(size >> 20) MB")
        }
        return result
    }

    private func withPackedData<T>(_ record: Record, _ body: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        if record.segments.count == 1 {
            let s = record.segments[0]
            return try volumes[s.volume].withUnsafeBytes { all in
                try body(UnsafeRawBufferPointer(rebasing: all[s.offset..<(s.offset + s.length)]))
            }
        }
        var joined = Data(capacity: record.packedSize)
        for s in record.segments {
            volumes[s.volume].withUnsafeBytes { all in
                joined.append(contentsOf: UnsafeRawBufferPointer(rebasing: all[s.offset..<(s.offset + s.length)]))
            }
        }
        return try joined.withUnsafeBytes(body)
    }

    // MARK: Volumes

    nonisolated(unsafe) private static let partVolumePattern = /(?i)(.*\.part)([0-9]+)(\.rar)/

    /// The name of the volume after `name`: x.part01.rar -> x.part02.rar, x.rar -> x.r00,
    /// x.r99 -> x.s00.
    static func nextVolumeName(_ name: String) -> String? {
        if let match = name.wholeMatch(of: partVolumePattern) {
            let digits = String(match.2)
            guard let number = Int(digits) else { return nil }
            let next = String(number + 1)
            let padded = String(repeating: "0", count: max(0, digits.count - next.count)) + next
            return String(match.1) + padded + String(match.3)
        }
        let ext = (name as NSString).pathExtension
        let stem = String(name.dropLast(ext.count))
        if ext.lowercased() == "rar" {
            return stem + (ext == "RAR" ? "R00" : "r00")
        }
        if ext.count == 3, let letter = ext.first, let number = Int(ext.dropFirst()) {
            if number < 99 {
                return stem + String(letter) + String(format: "%02d", number + 1)
            }
            guard let scalar = letter.unicodeScalars.first, let nextLetter = Unicode.Scalar(scalar.value + 1) else { return nil }
            return stem + String(Character(nextLetter)) + "00"
        }
        return nil
    }
}

// MARK: - Decoder sessions

/// A solid group's decoder, kept between reads so archive-order reading decodes once.
final class RARSession: @unchecked Sendable {
    enum Kind { case rar20, rar29, rar5, rar7 }

    let kind: Kind
    let windowSize: Int
    private(set) var groupStart: Int
    var next: Int
    private var v2: RAR2Decoder?
    private var v3: RAR3Decoder?
    private var v5: RAR5Decoder?

    init(kind: Kind, groupStart: Int, windowSize: Int) throws {
        self.kind = kind
        self.windowSize = windowSize
        self.groupStart = groupStart
        next = groupStart
        switch kind {
        case .rar20: v2 = try RAR2Decoder(windowSize: windowSize)
        case .rar29: v3 = try RAR3Decoder(windowSize: windowSize)
        case .rar5, .rar7: v5 = try RAR5Decoder(windowSize: windowSize)
        }
    }

    /// Points the session at a new stream; its first unpack call is non-solid and resets state.
    func restart(at groupStart: Int) {
        self.groupStart = groupStart
        next = groupStart
    }

    func unpack(_ input: UnsafeRawBufferPointer, solid: Bool, record: RARFilePart, output: RAROutput, stopWhenFull: Bool) throws {
        switch kind {
        case .rar20:
            guard record.unpackedSize >= 0 else { throw RARError.unsupported("RAR 2.0 entries of unknown size") }
            v2!.stopWhenFull = stopWhenFull
            try v2!.unpack(input, solid: solid, size: max(0, record.unpackedSize), output: output)
        case .rar29:
            v3!.stopWhenFull = stopWhenFull
            try v3!.unpack(input, solid: solid, output: output)
        case .rar5, .rar7:
            v5!.stopWhenFull = stopWhenFull
            try v5!.unpack(input, solid: solid, extendedDistances: kind == .rar7, output: output)
        }
    }
}

/// Holds at most one idle session; a reader takes it out while decoding.
final class RARSessionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RARSession?

    func take(groupStart: Int, upTo index: Int) -> RARSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let s = session, s.groupStart == groupStart, s.next <= index else { return nil }
        session = nil
        return s
    }

    func takeIdle(kind: RARSession.Kind, windowSize: Int) -> RARSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let s = session, s.kind == kind, s.windowSize >= windowSize else { return nil }
        session = nil
        return s
    }

    /// Drops the idle decoder and its memory.
    func clear() {
        lock.lock()
        session = nil
        lock.unlock()
    }

    func store(_ s: RARSession) {
        lock.lock()
        session = s
        lock.unlock()
    }
}
