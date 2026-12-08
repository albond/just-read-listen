import Foundation

// LZMA and LZMA2 decoders, written from the public-domain LZMA specification
// (lzma-specification.txt in the LZMA SDK). The decoder writes straight into its
// sliding dictionary and the streams copy finished bytes out of it, so a large
// folder is decoded in place, chunk by chunk, never held whole in memory.

/// The binary range decoder. Bytes come from a `SevenZipInput`; its buffer
/// pointers are loaded into `next`/`end` for the length of one decode call.
struct LZMARangeDecoder {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    var next: UnsafeMutablePointer<UInt8>
    var end: UnsafeMutablePointer<UInt8>
    unowned(unsafe) let input: SevenZipInput
    /// How many zero bytes were made up past the end of the input; non-zero means damage.
    var overrun = 0

    init(input: SevenZipInput) {
        self.input = input
        next = input.buffer + input.position
        end = input.buffer + input.end
    }

    mutating func load() {
        next = input.buffer + input.position
        end = input.buffer + input.end
    }

    mutating func store() {
        input.position = next - input.buffer
    }

    @inline(__always)
    mutating func byte() -> UInt32 {
        if next == end {
            input.position = input.end
            if input.refill() {
                next = input.buffer
                end = input.buffer + input.end
            } else {
                next = input.buffer
                end = input.buffer
                overrun += 1
                return 0
            }
        }
        let value = next.pointee
        next += 1
        return UInt32(value)
    }

    /// Reads the five start bytes of a range-coded stream.
    mutating func start() throws {
        range = 0xFFFF_FFFF
        let first = byte()
        code = 0
        for _ in 0..<4 { code = code << 8 | byte() }
        guard first == 0, code != range, overrun == 0 else { throw SevenZipError.damaged("lzma range coder start") }
    }

    @inline(__always)
    mutating func bit(_ p: UnsafeMutablePointer<UInt16>) -> Int {
        let prob = UInt32(p.pointee)
        let bound = (range >> 11) &* prob
        let result: Int
        if code < bound {
            range = bound
            p.pointee = UInt16(truncatingIfNeeded: prob &+ ((2048 &- prob) >> 5))
            result = 0
        } else {
            range &-= bound
            code &-= bound
            p.pointee = UInt16(truncatingIfNeeded: prob &- (prob >> 5))
            result = 1
        }
        if range < 0x0100_0000 {
            range <<= 8
            code = code << 8 | byte()
        }
        return result
    }

    @inline(__always)
    mutating func tree(_ p: UnsafeMutablePointer<UInt16>, _ bits: Int) -> Int {
        var m = 1
        for _ in 0..<bits { m = (m << 1) + bit(p + m) }
        return m - (1 << bits)
    }

    @inline(__always)
    mutating func reverseTree(_ p: UnsafeMutablePointer<UInt16>, _ bits: Int) -> Int {
        var m = 1
        var symbol = 0
        for i in 0..<bits {
            let b = bit(p + m)
            m = (m << 1) + b
            symbol |= b << i
        }
        return symbol
    }

    @inline(__always)
    mutating func direct(_ bits: Int) -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<bits {
            range >>= 1
            code &-= range
            let t = 0 &- (code >> 31)
            code &+= range & t
            if range < 0x0100_0000 {
                range <<= 8
                code = code << 8 | byte()
            }
            result = (result << 1) &+ (t &+ 1)
        }
        return result
    }

    /// Decodes a match or rep length (0-based) with the length coder at `p`.
    @inline(__always)
    mutating func length(_ p: UnsafeMutablePointer<UInt16>, _ posState: Int) -> Int {
        if bit(p) == 0 { return tree(p + LZMALayout.lenLow + (posState << 3), 3) }
        if bit(p + 1) == 0 { return 8 + tree(p + LZMALayout.lenMid + (posState << 3), 3) }
        return 16 + tree(p + LZMALayout.lenHigh, 8)
    }
}

/// Offsets of the probability groups in one flat table.
enum LZMALayout {
    static let isMatch = 0
    static let isRep = 192
    static let isRepG0 = 204
    static let isRepG1 = 216
    static let isRepG2 = 228
    static let isRep0Long = 240
    static let posSlot = 432
    static let specPos = 688
    static let align = 803
    static let lenCoder = 819
    static let repLenCoder = 1333
    static let literal = 1847
    // Inside a length coder.
    static let lenLow = 2
    static let lenMid = 130
    static let lenHigh = 258
}

/// The LZMA decoding core shared by the LZMA and LZMA2 streams.
final class LZMADecoder {
    let dictionary: UnsafeMutablePointer<UInt8>
    let dictionarySize: Int
    /// Write position in the dictionary.
    var position = 0
    /// The dictionary has wrapped at least once.
    var isFull = false
    /// Bytes decoded since the last dictionary reset (drives the pos and literal-pos bits).
    var total = 0

    private(set) var lc = 0
    private(set) var lp = 0
    private(set) var pb = 0
    private var probabilities: UnsafeMutablePointer<UInt16>
    private var probabilityCount: Int

    var state = 0
    var rep0: UInt32 = 0
    var rep1: UInt32 = 0
    var rep2: UInt32 = 0
    var rep3: UInt32 = 0
    /// Bytes of a match still to be copied when the last call hit its limit.
    var pendingLength = 0
    /// The end-of-stream marker was decoded.
    private(set) var sawEndMarker = false

    var rc: LZMARangeDecoder

    /// Dictionaries this large are refused rather than risking an allocation the device cannot meet.
    static let maximumDictionary = 1 << 30

    init(input: SevenZipInput, dictionarySize: Int) throws {
        guard dictionarySize <= Self.maximumDictionary else { throw SevenZipError.unsupported("lzma dictionary of \(dictionarySize) bytes") }
        self.dictionarySize = max(dictionarySize, 1)
        // calloc hands back lazily zeroed pages, so a large dictionary costs memory only as it fills,
        // yet no byte is ever undefined.
        guard let zeroed = calloc(self.dictionarySize, 1) else {
            throw SevenZipError.unsupported("lzma dictionary of \(dictionarySize) bytes")
        }
        dictionary = zeroed.bindMemory(to: UInt8.self, capacity: self.dictionarySize)
        probabilityCount = LZMALayout.literal + 0x300
        probabilities = .allocate(capacity: probabilityCount)
        rc = LZMARangeDecoder(input: input)
    }

    deinit {
        free(dictionary)
        probabilities.deallocate()
    }

    /// Sets lc/lp/pb, growing the literal table when needed.
    func setProperties(lc: Int, lp: Int, pb: Int) throws {
        guard lc <= 8, lp <= 4, pb <= 4 else { throw SevenZipError.damaged("lzma properties") }
        self.lc = lc
        self.lp = lp
        self.pb = pb
        let needed = LZMALayout.literal + (0x300 << (lc + lp))
        if needed > probabilityCount {
            probabilities.deallocate()
            probabilities = .allocate(capacity: needed)
            probabilityCount = needed
        }
    }

    func resetState() {
        probabilities.initialize(repeating: 1024, count: LZMALayout.literal + (0x300 << (lc + lp)))
        state = 0
        rep0 = 0
        rep1 = 0
        rep2 = 0
        rep3 = 0
        pendingLength = 0
    }

    func resetDictionary() {
        position = 0
        isFull = false
        total = 0
    }

    /// Appends raw bytes (an LZMA2 stored chunk) to the dictionary.
    func appendUncompressed(from input: SevenZipInput, count: Int) throws {
        guard position + count <= dictionarySize else { throw SevenZipError.damaged("lzma2 stored chunk") }
        try input.copy(into: dictionary + position, count: count)
        position += count
        total += count
    }

    /// Decodes until the dictionary write position reaches `limit` or the end marker shows up.
    func decode(until limit: Int) throws {
        guard position < limit, !sawEndMarker else { return }
        let probs = probabilities
        let dict = dictionary
        let size = dictionarySize
        var pos = position
        var total = self.total
        let full = isFull
        var state = self.state
        var rep0 = self.rep0, rep1 = self.rep1, rep2 = self.rep2, rep3 = self.rep3
        var rc = self.rc
        rc.load()
        let pbMask = (1 << pb) - 1
        let lpMask = (1 << lp) - 1
        let lc = self.lc
        var failure: String?

        // A match cut by the previous call's limit.
        if pendingLength > 0 {
            var src = pos - Int(rep0) - 1
            if src < 0 { src += size }
            let n = min(pendingLength, limit - pos)
            for _ in 0..<n {
                dict[pos] = dict[src]
                pos += 1
                src += 1
                if src == size { src = 0 }
            }
            total += n
            pendingLength -= n
        }

        while pos < limit {
            let posState = total & pbMask
            if rc.bit(probs + LZMALayout.isMatch + (state << 4) + posState) == 0 {
                // Literal.
                let previous: Int = pos > 0 ? Int(dict[pos - 1]) : (full ? Int(dict[size - 1]) : 0)
                let lit = probs + LZMALayout.literal + 0x300 * (((total & lpMask) << lc) + (previous >> (8 - lc)))
                var symbol = 1
                if state >= 7 {
                    guard rep0 < UInt32(full ? size : pos) else { failure = "lzma rep distance"; break }
                    var src = pos - Int(rep0) - 1
                    if src < 0 { src += size }
                    var matchByte = Int(dict[src])
                    repeat {
                        let matchBit = (matchByte >> 7) & 1
                        matchByte <<= 1
                        let b = rc.bit(lit + ((1 + matchBit) << 8) + symbol)
                        symbol = (symbol << 1) | b
                        if matchBit != b { break }
                    } while symbol < 0x100
                }
                while symbol < 0x100 { symbol = (symbol << 1) | rc.bit(lit + symbol) }
                dict[pos] = UInt8(truncatingIfNeeded: symbol)
                pos += 1
                total += 1
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                continue
            }

            var length: Int
            if rc.bit(probs + LZMALayout.isRep + state) != 0 {
                guard pos > 0 || full else { failure = "lzma rep before data"; break }
                if rc.bit(probs + LZMALayout.isRepG0 + state) == 0 {
                    guard rep0 < UInt32(full ? size : pos) else { failure = "lzma rep distance"; break }
                    if rc.bit(probs + LZMALayout.isRep0Long + (state << 4) + posState) == 0 {
                        // Short rep: one byte at rep0.
                        state = state < 7 ? 9 : 11
                        var src = pos - Int(rep0) - 1
                        if src < 0 { src += size }
                        dict[pos] = dict[src]
                        pos += 1
                        total += 1
                        continue
                    }
                } else {
                    let distance: UInt32
                    if rc.bit(probs + LZMALayout.isRepG1 + state) == 0 {
                        distance = rep1
                    } else {
                        if rc.bit(probs + LZMALayout.isRepG2 + state) == 0 {
                            distance = rep2
                        } else {
                            distance = rep3
                            rep3 = rep2
                        }
                        rep2 = rep1
                    }
                    rep1 = rep0
                    rep0 = distance
                    guard rep0 < UInt32(full ? size : pos) else { failure = "lzma rep distance"; break }
                }
                length = rc.length(probs + LZMALayout.repLenCoder, posState)
                state = state < 7 ? 8 : 11
            } else {
                rep3 = rep2
                rep2 = rep1
                rep1 = rep0
                length = rc.length(probs + LZMALayout.lenCoder, posState)
                state = state < 7 ? 7 : 10
                // Distance.
                let lenState = min(length, 3)
                let slot = rc.tree(probs + LZMALayout.posSlot + (lenState << 6), 6)
                var distance: UInt32
                if slot < 4 {
                    distance = UInt32(slot)
                } else {
                    let directBits = (slot >> 1) - 1
                    distance = UInt32(2 | (slot & 1)) << UInt32(directBits)
                    if slot < 14 {
                        distance &+= UInt32(rc.reverseTree(probs + LZMALayout.specPos + Int(distance) - slot, directBits))
                    } else {
                        distance &+= rc.direct(directBits - 4) << 4
                        distance &+= UInt32(rc.reverseTree(probs + LZMALayout.align, 4))
                    }
                }
                if distance == 0xFFFF_FFFF {
                    sawEndMarker = true
                    break
                }
                rep0 = distance
                let available = full ? size : pos
                guard distance < UInt32(available) else { failure = "lzma distance"; break }
            }

            // Copy the match.
            length += 2
            var src = pos - Int(rep0) - 1
            if src < 0 { src += size }
            let n = min(length, limit - pos)
            if src + n <= size, src + n <= pos || pos + n <= src {
                (dict + pos).update(from: dict + src, count: n)
                pos += n
            } else {
                for _ in 0..<n {
                    dict[pos] = dict[src]
                    pos += 1
                    src += 1
                    if src == size { src = 0 }
                }
            }
            total += n
            pendingLength = length - n
        }

        rc.store()
        self.rc = rc
        position = pos
        self.total = total
        self.state = state
        self.rep0 = rep0
        self.rep1 = rep1
        self.rep2 = rep2
        self.rep3 = rep3
        try rc.input.checkFailure()
        if let failure { throw SevenZipError.damaged(failure) }
        if rc.overrun > 0 { throw SevenZipError.damaged("lzma input ended early") }
    }

    /// Moves `count` finished bytes ending at the write position into `buffer`.
    func copyOut(from start: Int, to buffer: UnsafeMutablePointer<UInt8>) -> Int {
        let n = position - start
        if n > 0 { buffer.update(from: dictionary + start, count: n) }
        return n
    }

    /// Wraps the write position once the dictionary is filled to its end.
    func wrapIfNeeded() {
        if position == dictionarySize {
            position = 0
            isFull = true
        }
    }
}

/// An LZMA stream as stored by the 7z "LZMA" coder: five property bytes, a known unpacked size.
final class LZMAStream: SevenZipInStream {
    private let input: SevenZipInput
    private let decoder: LZMADecoder
    private var remaining: Int
    private var started = false

    init(_ source: SevenZipInStream, properties: [UInt8], size: Int) throws {
        guard properties.count >= 5 else { throw SevenZipError.damaged("lzma properties") }
        var d = Int(properties[0])
        guard d < 9 * 5 * 5 else { throw SevenZipError.damaged("lzma properties") }
        let lc = d % 9
        d /= 9
        let lp = d % 5
        let pb = d / 5
        let dict32 = UInt32(properties[1]) | UInt32(properties[2]) << 8 | UInt32(properties[3]) << 16 | UInt32(properties[4]) << 24
        let dictionary = Int(min(UInt64(dict32), UInt64(Int.max)))
        input = SevenZipInput(source)
        remaining = size
        decoder = try LZMADecoder(input: input, dictionarySize: max(min(dictionary, size), 4096))
        try decoder.setProperties(lc: lc, lp: lp, pb: pb)
        decoder.resetState()
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        guard remaining > 0, count > 0 else { return 0 }
        if !started {
            decoder.rc.load()
            try decoder.rc.start()
            decoder.rc.store()
            started = true
        }
        decoder.wrapIfNeeded()
        let start = decoder.position
        let limit = start + min(count, remaining, decoder.dictionarySize - start)
        try decoder.decode(until: limit)
        let n = decoder.copyOut(from: start, to: buffer)
        guard n > 0 else { throw SevenZipError.damaged("lzma stream ended early") }
        remaining -= n
        return n
    }
}

/// An LZMA2 stream: a sequence of stored and LZMA chunks with resets between them.
final class LZMA2Stream: SevenZipInStream {
    private let input: SevenZipInput
    private let decoder: LZMADecoder
    private var remaining: Int
    /// Unpacked bytes left in the current chunk.
    private var chunkLeft = 0
    private var chunkIsLZMA = false
    /// Where the current LZMA chunk's packed bytes end, in input bytes consumed.
    private var chunkPackedEnd = 0
    private var needDictionaryReset = true
    private var needProperties = true
    private var ended = false

    init(_ source: SevenZipInStream, properties: [UInt8], size: Int) throws {
        guard let p = properties.first, p <= 40 else { throw SevenZipError.damaged("lzma2 properties") }
        let dict64: UInt64 = p == 40 ? UInt64(UInt32.max) : UInt64(2 | (p & 1)) << UInt64(p / 2 + 11)
        let dictionary = Int(min(dict64, UInt64(Int.max)))
        input = SevenZipInput(source)
        remaining = size
        decoder = try LZMADecoder(input: input, dictionarySize: max(min(dictionary, size), 4096))
    }

    private func nextChunk() throws -> Bool {
        if chunkIsLZMA {
            // The range coder must have used exactly the packed bytes of the chunk.
            let consumed = input.consumed
            guard consumed <= chunkPackedEnd else { throw SevenZipError.damaged("lzma2 chunk overrun") }
            if consumed < chunkPackedEnd { try input.skip(chunkPackedEnd - consumed) }
            guard decoder.pendingLength == 0 else { throw SevenZipError.damaged("lzma2 match across chunks") }
        }
        guard let control = input.byte() else {
            try input.checkFailure()
            throw SevenZipError.damaged("lzma2 stream ended early")
        }
        if control == 0 {
            ended = true
            return false
        }
        func byte() throws -> Int {
            guard let b = input.byte() else {
                try input.checkFailure()
                throw SevenZipError.damaged("lzma2 chunk header")
            }
            return Int(b)
        }
        if control == 1 || control == 2 {
            if control == 1 {
                decoder.resetDictionary()
                decoder.resetState()
                needDictionaryReset = false
                needProperties = true
            } else if needDictionaryReset {
                throw SevenZipError.damaged("lzma2 missing dictionary reset")
            }
            chunkLeft = (try byte() << 8 | byte()) + 1
            chunkIsLZMA = false
            return true
        }
        guard control >= 0x80 else { throw SevenZipError.damaged("lzma2 control byte") }
        let unpacked = (Int(control & 0x1F) << 16 | (try byte() << 8) | (try byte())) + 1
        let packed = (try byte() << 8 | byte()) + 1
        let reset = (control >> 5) & 3
        if reset == 3 {
            decoder.resetDictionary()
            needDictionaryReset = false
        } else if needDictionaryReset {
            throw SevenZipError.damaged("lzma2 missing dictionary reset")
        }
        if reset >= 2 {
            var d = try byte()
            guard d < 9 * 5 * 5 else { throw SevenZipError.damaged("lzma2 properties") }
            let lc = d % 9
            d /= 9
            let lp = d % 5
            let pb = d / 5
            guard lc + lp <= 4 else { throw SevenZipError.damaged("lzma2 properties") }
            try decoder.setProperties(lc: lc, lp: lp, pb: pb)
            needProperties = false
        } else if needProperties {
            throw SevenZipError.damaged("lzma2 missing properties")
        }
        if reset >= 1 { decoder.resetState() }
        chunkLeft = unpacked
        chunkIsLZMA = true
        chunkPackedEnd = input.consumed + packed
        decoder.rc.load()
        try decoder.rc.start()
        decoder.rc.store()
        return true
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        guard remaining > 0, count > 0, !ended else { return 0 }
        while chunkLeft == 0 {
            guard try nextChunk() else { throw SevenZipError.damaged("lzma2 stream ended early") }
        }
        decoder.wrapIfNeeded()
        let start = decoder.position
        let n = min(count, remaining, chunkLeft, decoder.dictionarySize - start)
        if chunkIsLZMA {
            try decoder.decode(until: start + n)
            guard decoder.position == start + n else { throw SevenZipError.damaged("lzma2 chunk ended early") }
        } else {
            try decoder.appendUncompressed(from: input, count: n)
        }
        _ = decoder.copyOut(from: start, to: buffer)
        chunkLeft -= n
        remaining -= n
        return n
    }
}
