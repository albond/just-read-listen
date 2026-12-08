import CoreGraphics
import Foundation

/// What a page cut reads from a chapter's column: for every entry (a line or a picture) its top and its foot in
/// whole 1/32 pt, and the marks the cut obeys.
public protocol CutColumn {
    var count: Int { get }
    /// Top of the entry, down from the top of the column, in 1/32 pt.
    func qTop(_ entry: Int) -> Int
    /// The lowest point the entry draws, in 1/32 pt: a page holds what fits down to here.
    func qFoot(_ entry: Int) -> Int
    /// A heading line: it is never left alone at the foot of a page.
    func isHeading(_ entry: Int) -> Bool
    /// A picture: alone on its page.
    func isPicture(_ entry: Int) -> Bool
    /// The first entry of a segment (a stretch of text or a picture).
    func startsRun(_ entry: Int) -> Bool
    /// Some entry stands higher than the one before it: a later cell of a table row set side by side.
    var hasOverlaps: Bool { get }
}

public extension CutColumn {
    var hasOverlaps: Bool { false }
}

/// A chapter's column at one width, reduced to what cutting pages needs: about 8 bytes per line.
public struct LineTable: Sendable, Hashable, CutColumn {
    /// Units per point.
    public static let scale = 32
    /// A u16 that stands for "the value is in the escapes".
    static let escapeMark: UInt16 = 0xFFFF
    static let locationMask: UInt32 = (1 << 28) - 1
    static let headingBit: UInt32 = 1 << 28
    static let hyphenBit: UInt32 = 1 << 29
    static let runBit: UInt32 = 1 << 30
    static let pictureBit: UInt32 = 1 << 31

    /// A step or a foot that does not fit in a u16 (a picture taller than 2047 pt, a negative step).
    public struct Escape: Sendable, Hashable {
        /// Entry << 1 | field, field 0 = step, 1 = foot.
        public var key: UInt32
        public var value: Int32
    }

    private(set) var words: [UInt32] = []
    private(set) var steps: [UInt16] = []
    private(set) var feet: [UInt16] = []
    private(set) var runs: [UInt32] = []
    private(set) var escapes: [Escape] = []
    /// Height of the column, the space after its last paragraph included, in 1/32 pt.
    public private(set) var heightQ = 0
    /// Absolute tops, decoded once from the steps: not part of the encoded table.
    private var tops: [Int32] = []
    /// Some start did not fit in 28 bits: the table cuts, but it is not to be stored.
    public private(set) var locationsFit = true

    /// A length in points as 1/32 pt, rounded half to even.
    public static func quantise(_ value: CGFloat) -> Int { Int((value * CGFloat(scale)).rounded(.toNearestOrEven)) }

    /// A page height as 1/32 pt, rounded down, so the height itself adds no room. Tops and feet are rounded to the
    /// nearest 1/32 pt, so a line whose float foot is past the page by less than that can still be kept on it.
    public static func quantise(height: CGFloat) -> Int { Int((height * CGFloat(scale)).rounded(.down)) }

    public init(_ column: ChapterLines) { self = column.table }

    init(entries: [ChapterLines.Entry], lines: [[TypesetLine]], height: CGFloat) {
        let count = entries.count
        words.reserveCapacity(count)
        steps.reserveCapacity(count)
        feet.reserveCapacity(count)
        tops.reserveCapacity(count)
        var previousTop = 0
        var previousSegment = -1
        for (index, entry) in entries.enumerated() {
            var word: UInt32
            let location: Int
            switch entry.kind {
            case .picture:
                location = entry.block
                word = Self.pictureBit
            case .line(let segment, let line):
                location = lines[segment][line].range.location
                word = lines[segment][line].hyphenated ? Self.hyphenBit : 0
            }
            if location < 0 || location > Int(Self.locationMask) { locationsFit = false }
            word |= UInt32(clamping: max(location, 0)) & Self.locationMask
            if entry.heading { word |= Self.headingBit }
            if entry.segment != previousSegment {
                word |= Self.runBit
                runs.append(UInt32(entry.segment))
                previousSegment = entry.segment
            }
            words.append(word)
            let top = Self.quantise(entry.top), foot = Self.quantise(entry.foot)
            steps.append(store(top - previousTop, entry: index, field: 0))
            feet.append(store(foot - top, entry: index, field: 1))
            tops.append(Int32(clamping: top))
            previousTop = top
        }
        heightQ = Self.quantise(height)
    }

    private mutating func store(_ value: Int, entry: Int, field: UInt32) -> UInt16 {
        if value >= 0, value < Int(Self.escapeMark) { return UInt16(value) }
        escapes.append(Escape(key: UInt32(entry) << 1 | field, value: Int32(clamping: value)))
        return Self.escapeMark
    }

    private func escaped(_ entry: Int, field: UInt32) -> Int {
        let key = UInt32(entry) << 1 | field
        var low = 0, high = escapes.count
        while low < high {
            let middle = (low + high) / 2
            if escapes[middle].key < key { low = middle + 1 } else { high = middle }
        }
        return low < escapes.count && escapes[low].key == key ? Int(escapes[low].value) : 0
    }

    // MARK: Reading

    public var count: Int { words.count }
    public func qTop(_ entry: Int) -> Int { Int(tops[entry]) }
    public func qFoot(_ entry: Int) -> Int {
        let foot = feet[entry]
        return Int(tops[entry]) + (foot == Self.escapeMark ? escaped(entry, field: 1) : Int(foot))
    }
    public func isHeading(_ entry: Int) -> Bool { words[entry] & Self.headingBit != 0 }
    public func isPicture(_ entry: Int) -> Bool { words[entry] & Self.pictureBit != 0 }
    public func startsRun(_ entry: Int) -> Bool { words[entry] & Self.runBit != 0 }
    public func isHyphenated(_ entry: Int) -> Bool { words[entry] & Self.hyphenBit != 0 }
    /// A step up is stored in the escapes: only a later cell of a table row has one.
    public var hasOverlaps: Bool { escapes.contains { $0.key & 1 == 0 && $0.value < 0 } }
    /// Where a line starts in its stretch of set text; the block of a picture.
    public func location(_ entry: Int) -> Int { Int(words[entry] & Self.locationMask) }
    public var runCount: Int { runs.count }
    /// The segment of the column a run is.
    public func segment(ofRun run: Int) -> Int { Int(runs[run]) }
    /// The first entry of a segment, nil when the segment set nothing.
    public func firstEntry(ofSegment segment: Int) -> Int? {
        var run = 0
        for entry in 0..<count where startsRun(entry) {
            if Int(runs[run]) == segment { return entry }
            run += 1
        }
        return nil
    }

    /// Bytes the table holds in memory, the decoded tops included.
    public var cost: Int { words.count * 12 + runs.count * 4 + escapes.count * 8 + 64 }

    // MARK: Codec

    public enum DecodingError: Error { case truncated, badMagic, malformed }

    static let magic: UInt32 = 0x524C_524A  // "JRLR", little-endian

    /// The table as compact little-endian bytes: a 20-byte header (magic, entries, runs, escapes, height), then the
    /// words, steps, feet, runs and escapes. About 8 bytes per line.
    public func encoded() -> Data {
        var data = Data(capacity: 20 + words.count * 8 + runs.count * 4 + escapes.count * 8)
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(Self.magic)
        put(UInt32(words.count))
        put(UInt32(runs.count))
        put(UInt32(escapes.count))
        put(UInt32(bitPattern: Int32(clamping: heightQ)))
        words.forEach(put)
        steps.forEach(put16)
        feet.forEach(put16)
        runs.forEach(put)
        for escape in escapes {
            put(escape.key)
            put(UInt32(bitPattern: escape.value))
        }
        return data
    }

    public init(decoding data: Data) throws {
        try self.init(decoding: data, scan: .standard)
    }

    /// Decodes a table, its tops summed up from the steps by `scan` (the arrays are copied in
    /// bulk, the running sum is the one scan over every line).
    public init(decoding data: Data, scan: PrefixScan) throws {
        let header = 20
        guard data.count >= header else { throw DecodingError.truncated }
        let (magic, count, runCount, escapeCount, height) = data.withUnsafeBytes { raw in
            (UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
             Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))),
             Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))),
             Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self))),
             Int32(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self))))
        }
        guard magic == Self.magic else { throw DecodingError.badMagic }
        guard count < 1 << 28, runCount < 1 << 28, escapeCount < 1 << 28,
              data.count - header == count * 8 + runCount * 4 + escapeCount * 8 else { throw DecodingError.truncated }
        heightQ = Int(height)
        data.withUnsafeBytes { raw in
            var at = header
            func copy<T: FixedWidthInteger>(_ n: Int, _ type: T.Type) -> [T] {
                let size = MemoryLayout<T>.size
                let values = [T](unsafeUninitializedCapacity: n) { buffer, initialised in
                    if n > 0 { UnsafeMutableRawBufferPointer(buffer).copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[at..<(at + n * size)])) }
                    initialised = n
                }
                at += n * size
                #if _endian(big)
                return values.map { T(littleEndian: $0) }
                #else
                return values
                #endif
            }
            words = copy(count, UInt32.self)
            steps = copy(count, UInt16.self)
            feet = copy(count, UInt16.self)
            runs = copy(runCount, UInt32.self)
            let pairs = copy(escapeCount * 2, UInt32.self)
            escapes = (0..<escapeCount).map { Escape(key: pairs[2 * $0], value: Int32(bitPattern: pairs[2 * $0 + 1])) }
        }
        guard zip(escapes, escapes.dropFirst()).allSatisfy({ $0.key < $1.key }),
              escapes.allSatisfy({ Int($0.key >> 1) < count })
        else { throw DecodingError.malformed }
        var starts = 0
        for word in words where word & Self.runBit != 0 { starts += 1 }
        guard starts == runCount else { throw DecodingError.malformed }
        var stepEscapes: [(entry: Int, value: Int32)] = []
        for escape in escapes where escape.key & 1 == 0 { stepEscapes.append((Int(escape.key >> 1), escape.value)) }
        tops = scan.tops(steps: steps, escapes: stepEscapes)
    }

    /// The check a table passes before it may be kept on disk: it decodes to itself, tops never go up from one run
    /// to the next and never above their run's first top (a later cell of a table row goes back up to the row's
    /// top), no foot is above its top, lines start further on within a run, runs go forward and name real
    /// segments.
    public func isSound(segmentCount: Int) -> Bool {
        guard locationsFit, let back = try? LineTable(decoding: encoded()), back == self else { return false }
        var previousRun = -1, run = 0, runTop = 0
        for entry in 0..<count {
            if entry > 0, qTop(entry) < (startsRun(entry) ? qTop(entry - 1) : runTop) { return false }
            if startsRun(entry) { runTop = qTop(entry) }
            if qFoot(entry) < qTop(entry) { return false }
            if startsRun(entry) {
                let segment = Int(runs[run])
                guard segment > previousRun, segment < segmentCount else { return false }
                previousRun = segment
                run += 1
            } else if entry == 0 || location(entry) <= location(entry - 1) {
                return false
            }
        }
        return run == runs.count && zip(escapes, escapes.dropFirst()).allSatisfy { $0.key < $1.key }
    }
}
