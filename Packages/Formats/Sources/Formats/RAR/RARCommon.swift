import Foundation

/// Why a RAR archive or one of its entries could not be read.
public enum RARError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The data does not start with (or contain, for self-extracting files) a RAR signature.
    case notARARArchive
    /// The file list itself is encrypted, so nothing can be listed without a password.
    case encryptedHeaders
    /// This entry is encrypted and needs a password, which this reader does not handle.
    case encrypted(String)
    /// A feature this reader does not implement (named in the message).
    case unsupported(String)
    /// The archive structure or the compressed data is broken.
    case damaged(String)
    /// No entry has this name.
    case missingEntry(String)
    /// The entry continues in a volume that was not found next to the first one.
    case missingVolume(String)
    /// The entry decoded, but its checksum does not match the one stored in the archive.
    case checksumMismatch(String)

    public var description: String {
        switch self {
        case .notARARArchive: "not a RAR archive"
        case .encryptedHeaders: "the RAR archive's file list is encrypted"
        case .encrypted(let name): "\(name) is encrypted"
        case .unsupported(let what): "unsupported RAR feature: \(what)"
        case .damaged(let what): "damaged RAR data: \(what)"
        case .missingEntry(let name): "no such entry: \(name)"
        case .missingVolume(let name): "\(name) needs a missing volume"
        case .checksumMismatch(let name): "checksum mismatch in \(name)"
        }
    }
}

// MARK: - Bit input

/// Reads a byte buffer as a most-significant-bit-first bit stream, the order both RAR
/// compression generations use. Reading past the end yields zero bits; `isOverrun` tells
/// the decoders when that has happened so they can stop.
struct RARBitReader {
    private let base: UnsafePointer<UInt8>?
    let count: Int
    private var next = 0
    private var buffer: UInt64 = 0
    private var available = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
        count = bytes.count
    }

    /// Bits consumed so far.
    var bitPosition: Int { next &* 8 &- available }
    var isOverrun: Bool { bitPosition > count &* 8 }
    /// True once fewer than `bits` real bits remain.
    func isNearEnd(_ bits: Int) -> Bool { bitPosition &+ bits > count &* 8 }

    /// Ensures at least 33 bits are buffered.
    @inline(__always) mutating func refill() {
        if available > 32 { return }
        if let base, next &+ 4 <= count {
            let v = UInt32(base[next]) << 24 | UInt32(base[next &+ 1]) << 16
                | UInt32(base[next &+ 2]) << 8 | UInt32(base[next &+ 3])
            buffer |= UInt64(v) &<< UInt64(32 &- available)
            available &+= 32
            next &+= 4
        } else {
            while available <= 56 {
                var byte: UInt8 = 0
                if let base, next < count { byte = base[next] }
                buffer |= UInt64(byte) &<< UInt64(56 &- available)
                available &+= 8
                next &+= 1
            }
        }
    }

    /// The next 16 bits without consuming them.
    @inline(__always) mutating func peek16() -> UInt32 {
        refill()
        return UInt32(truncatingIfNeeded: buffer &>> 48)
    }

    @inline(__always) mutating func skip(_ n: Int) {
        buffer = buffer &<< UInt64(n)
        available &-= n
    }

    /// Reads `n` bits, 0...32.
    @inline(__always) mutating func bits(_ n: Int) -> UInt32 {
        if n == 0 { return 0 }
        refill()
        let v = UInt32(truncatingIfNeeded: buffer &>> UInt64(64 &- n))
        skip(n)
        return v
    }

    /// Reads up to 64 bits as an integer.
    mutating func wideBits(_ n: Int) -> Int {
        if n <= 32 { return Int(truncatingIfNeeded: bits(n)) }
        let high = UInt64(bits(n - 32))
        return Int(truncatingIfNeeded: high << 32 | UInt64(bits(32)))
    }

    mutating func alignToByte() {
        skip(available & 7)
    }

    /// Moves to a byte offset, dropping what was buffered.
    mutating func seek(toByte offset: Int) {
        next = offset
        buffer = 0
        available = 0
    }
}

// MARK: - Huffman decoding

/// A canonical Huffman decoder in the layout both RAR generations use: codes are assigned in
/// order of length, then symbol; short codes resolve through one table lookup.
struct RARHuffman {
    /// Left-aligned 16-bit upper limits for each code length.
    private var decodeLen = [UInt32](repeating: 0, count: 16)
    /// First index into `decodeNum` for each code length.
    private var decodePos = [Int](repeating: 0, count: 16)
    private var decodeNum: [UInt16]
    private var quickLen: [UInt8]
    private var quickNum: [UInt16]
    private let quickBits: Int
    let capacity: Int

    init(capacity: Int, quickBits: Int) {
        self.capacity = capacity
        self.quickBits = quickBits
        decodeNum = [UInt16](repeating: 0, count: capacity)
        quickLen = [UInt8](repeating: 0, count: 1 << quickBits)
        quickNum = [UInt16](repeating: 0, count: 1 << quickBits)
    }

    /// Builds the decoder from code lengths (0 means the symbol is absent; at most 15).
    mutating func build(_ lengths: UnsafeBufferPointer<UInt8>) {
        let size = min(lengths.count, capacity)
        var counts = [Int](repeating: 0, count: 16)
        for i in 0..<size { counts[Int(lengths[i] & 0xF)] += 1 }
        counts[0] = 0
        decodeLen[0] = 0
        decodePos[0] = 0
        var upper: UInt32 = 0
        for i in 1..<16 {
            upper &+= UInt32(counts[i])
            decodeLen[i] = upper &<< UInt32(16 - i)
            upper &*= 2
            decodePos[i] = decodePos[i - 1] + counts[i - 1]
        }
        for i in 0..<capacity { decodeNum[i] = 0 }
        var fill = decodePos
        for symbol in 0..<size {
            let len = Int(lengths[symbol] & 0xF)
            if len != 0 {
                let at = fill[len]
                if at < capacity { decodeNum[at] = UInt16(symbol) }
                fill[len] += 1
            }
        }
        // Quick table for codes up to quickBits long.
        var len = 1
        let quickCount = 1 << quickBits
        for code in 0..<quickCount {
            let field = UInt32(code) << UInt32(16 - quickBits)
            while len < quickBits && field >= decodeLen[len] { len += 1 }
            if field < decodeLen[len] {
                let dist = Int((field &- decodeLen[len - 1]) >> UInt32(16 - len))
                let pos = decodePos[len] + dist
                quickLen[code] = UInt8(len)
                quickNum[code] = pos < capacity ? decodeNum[pos] : 0
            } else {
                quickLen[code] = 0
                quickNum[code] = 0
            }
        }
    }

    @inline(__always) func decode(_ r: inout RARBitReader) -> Int {
        let field = r.peek16() & 0xFFFE
        if field < decodeLen[quickBits] {
            let code = Int(field >> UInt32(16 - quickBits))
            r.skip(Int(quickLen[code]))
            return Int(quickNum[code])
        }
        var bits = 15
        var b = quickBits + 1
        while b < 15 {
            if field < decodeLen[b] { bits = b; break }
            b += 1
        }
        r.skip(bits)
        let dist = Int((field &- decodeLen[bits - 1]) >> UInt32(16 - bits))
        var pos = decodePos[bits] + dist
        if pos >= capacity || pos < 0 { pos = 0 }
        return Int(decodeNum[pos])
    }
}

/// Reads the 20 bit-length codes that start every RAR 2.9 and RAR 5 table set.
/// A length of 15 is an escape: the next four bits give a run of zero lengths.
func rarReadBitLengths(_ r: inout RARBitReader, into lengths: inout [UInt8]) {
    var i = 0
    let count = lengths.count
    while i < count {
        let length = UInt8(r.bits(4))
        if length == 15 {
            let zeros = Int(r.bits(4))
            if zeros == 0 {
                lengths[i] = 15
                i += 1
            } else {
                var run = zeros + 2
                while run > 0 && i < count {
                    lengths[i] = 0
                    i += 1
                    run -= 1
                }
            }
        } else {
            lengths[i] = length
            i += 1
        }
    }
}

// MARK: - Window and output

/// The sliding dictionary: a zero-filled power-of-two ring. Zero fill matters because broken
/// or crafted data may refer to bytes before the start of the stream.
final class RARWindowStorage: @unchecked Sendable {
    let base: UnsafeMutablePointer<UInt8>
    let size: Int

    init(size: Int) throws {
        guard let raw = calloc(size, 1) else { throw RARError.unsupported("not enough memory for a \(size >> 20) MB dictionary") }
        base = raw.assumingMemoryBound(to: UInt8.self)
        self.size = size
    }

    deinit { free(base) }
}

/// Thrown by an output handler that wants no more data; never escapes the archive API.
struct RARStopSignal: Error {}

/// Receives the decoded bytes of one entry: keeps at most `limit` of them (the entry's size or
/// the caller's prefix), checksums what it keeps, and either collects or streams them.
final class RAROutput {
    let limit: Int
    let discard: Bool
    private(set) var produced = 0
    private(set) var kept = 0
    private(set) var crc: UInt32 = 0
    /// The streaming handler asked to stop.
    private(set) var stopped = false
    /// Set to also hash the kept bytes with BLAKE2sp.
    var blake2: RARBlake2sp?
    private var storage: UnsafeMutableRawPointer?
    private let handler: ((UnsafeRawBufferPointer) throws -> Bool)?
    private let collect: Bool

    private var capacity = 0

    /// Collects up to `limit` bytes into memory; `Int.max` collects whatever the stream holds.
    init(collecting limit: Int) {
        self.limit = max(0, limit)
        discard = false
        collect = true
        handler = nil
        capacity = self.limit == Int.max ? 1 << 16 : self.limit
        if capacity > 0 { storage = malloc(capacity) }
    }

    /// Decodes and drops everything (a solid archive's earlier entries).
    init(discarding expected: Int) {
        limit = max(0, expected)
        discard = true
        collect = false
        handler = nil
    }

    /// Passes chunks to `handler`, which returns false to stop early.
    init(streaming limit: Int, handler: @escaping (UnsafeRawBufferPointer) throws -> Bool) {
        self.limit = max(0, limit)
        discard = false
        collect = false
        self.handler = handler
    }

    deinit { if let storage { free(storage) } }

    var isFull: Bool { kept >= limit }

    func write(_ pointer: UnsafePointer<UInt8>, _ count: Int) throws {
        guard count > 0 else { return }
        produced += count
        if discard { return }
        let take = min(count, limit - kept)
        guard take > 0 else { return }
        let chunk = UnsafeRawBufferPointer(start: pointer, count: take)
        crc = CRC32.update(crc, chunk)
        blake2?.update(pointer, take)
        if collect {
            if kept + take > capacity {
                let grown = max(kept + take, capacity * 2)
                guard let bigger = realloc(storage, grown) else { throw RARError.unsupported("not enough memory") }
                storage = bigger
                capacity = grown
            }
            guard let storage else { return }
            (storage + kept).copyMemory(from: pointer, byteCount: take)
            kept += take
        } else {
            kept += take
            if let handler, try !handler(chunk) {
                stopped = true
                throw RARStopSignal()
            }
        }
    }

    /// Hands over the collected bytes without copying them.
    func takeData() -> Data {
        guard let storage, kept > 0 else { return Data() }
        self.storage = nil
        if kept < limit, let shrunk = realloc(storage, kept) {
            return Data(bytesNoCopy: shrunk, count: kept, deallocator: .free)
        }
        return Data(bytesNoCopy: storage, count: kept, deallocator: .free)
    }
}
