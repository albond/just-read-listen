import Foundation

// A streaming bzip2 decoder written from the format's published description:
// stream header, blocks of Huffman-coded MTF/RLE symbols, the inverse
// Burrows-Wheeler transform and the final run-length stage. One block (at most
// 900 kB) is held at a time. Concatenated streams are read one after another.

final class BZip2Stream: SevenZipInStream {
    private let input: SevenZipInput
    private var remaining: Int

    private var bitBuffer: UInt64 = 0
    private var bitCount = 0
    private var overrun = 0

    private var blockSizeLimit = 0
    private var streamEnded = true
    private var finished = false

    /// The block after the inverse BWT: low byte is the symbol, upper 24 bits the next index.
    private var tt: [UInt32] = []
    private var blockLeft = 0
    private var tPos = 0

    // Final run-length stage.
    private var lastByte = -1
    private var runLength = 0
    private var repeatLeft = 0

    init(_ source: SevenZipInStream, size: Int) {
        input = SevenZipInput(source)
        remaining = size
    }

    // MARK: Bits

    @inline(__always)
    private func nextByte() -> UInt8? {
        let input = input
        if input.position < input.end {
            let b = input.buffer[input.position]
            input.position += 1
            return b
        }
        return input.byte()
    }

    @inline(__always)
    private func bits(_ n: Int) -> Int {
        while bitCount < n {
            let byte: UInt8
            if let b = nextByte() {
                byte = b
            } else {
                byte = 0
                overrun += 1
            }
            bitBuffer = bitBuffer << 8 | UInt64(byte)
            bitCount += 8
        }
        bitCount -= n
        return Int((bitBuffer >> UInt64(bitCount)) & ((1 << UInt64(n)) - 1))
    }

    @inline(__always)
    private func bit() -> Int { bits(1) }

    // MARK: Stream and block headers

    /// Reads "BZh1".."BZh9"; false when the input has nothing more.
    private func startStream() throws -> Bool {
        bitCount = 0
        guard let b = input.byte() else {
            try input.checkFailure()
            return false
        }
        guard b == 0x42, input.byte() == 0x5A, input.byte() == 0x68, let level = input.byte(),
              level >= 0x31, level <= 0x39 else { throw SevenZipError.damaged("bzip2 header") }
        blockSizeLimit = Int(level - 0x30) * 100_000
        streamEnded = false
        return true
    }

    /// Decodes the next block into `tt`; false at the end of the data.
    private func nextBlock() throws -> Bool {
        while true {
            if streamEnded {
                guard try startStream() else { return false }
            }
            let magic = bits(24) << 24 | bits(24)
            if magic == 0x1772_4538_5090 {
                _ = bits(32)  // combined CRC
                streamEnded = true
                continue
            }
            guard magic == 0x3141_5926_5359 else { throw SevenZipError.damaged("bzip2 block magic") }
            try decodeBlock()
            return true
        }
    }

    private func decodeBlock() throws {
        _ = bits(32)  // block CRC; the 7z entry CRC covers the result
        if bit() != 0 { throw SevenZipError.unsupported("randomized bzip2 block") }
        let origin = bits(24)

        // Symbols in use.
        var seqToUnseq = [UInt8](repeating: 0, count: 256)
        var inUse = 0
        let groups16 = bits(16)
        for i in 0..<16 where groups16 & (0x8000 >> i) != 0 {
            let row = bits(16)
            for j in 0..<16 where row & (0x8000 >> j) != 0 {
                seqToUnseq[inUse] = UInt8(i * 16 + j)
                inUse += 1
            }
        }
        guard inUse > 0 else { throw SevenZipError.damaged("bzip2 symbol map") }
        let alphabetSize = inUse + 2

        let groupCount = bits(3)
        let selectorCount = bits(15)
        guard (2...6).contains(groupCount), selectorCount >= 1 else { throw SevenZipError.damaged("bzip2 tables") }

        // Selectors, MTF-coded in unary.
        var mtfGroups = [UInt8](0..<UInt8(groupCount))
        var selectors = [UInt8]()
        selectors.reserveCapacity(min(selectorCount, 18_002))
        for _ in 0..<selectorCount {
            var j = 0
            while bit() == 1 {
                j += 1
                guard j < groupCount else { throw SevenZipError.damaged("bzip2 selector") }
            }
            let value = mtfGroups[j]
            if j > 0 {
                for k in stride(from: j, to: 0, by: -1) { mtfGroups[k] = mtfGroups[k - 1] }
                mtfGroups[0] = value
            }
            if selectors.count < 18_002 { selectors.append(value) }
            guard overrun == 0 else { throw SevenZipError.damaged("bzip2 ended early") }
        }

        // Code lengths, delta-coded.
        var tables: [BZip2Huffman] = []
        for _ in 0..<groupCount {
            var lengths = [UInt8](repeating: 0, count: alphabetSize)
            var current = bits(5)
            for i in 0..<alphabetSize {
                while true {
                    guard (1...20).contains(current), overrun == 0 else { throw SevenZipError.damaged("bzip2 code lengths") }
                    if bit() == 0 { break }
                    current += bit() == 0 ? 1 : -1
                }
                lengths[i] = UInt8(current)
            }
            tables.append(try BZip2Huffman(lengths: lengths))
        }

        // Symbols: MTF indexes with RUNA/RUNB zero runs.
        if tt.count < blockSizeLimit { tt = [UInt32](repeating: 0, count: blockSizeLimit) }
        var counts = [Int](repeating: 0, count: 256)
        var mtf = [UInt8](0...255)
        let endOfBlock = inUse + 1
        var count = 0
        var selectorIndex = 0
        var groupLeft = 0
        var table = tables[0]
        var run = 0
        var runWeight = 1
        let limit = blockSizeLimit

        try tt.withUnsafeMutableBufferPointer { ttBuffer in
            let out = ttBuffer.baseAddress!
            try mtf.withUnsafeMutableBufferPointer { mtfBuffer in
                let list = mtfBuffer.baseAddress!
                while true {
                    if groupLeft == 0 {
                        guard selectorIndex < selectors.count else { throw SevenZipError.damaged("bzip2 selectors") }
                        table = tables[Int(selectors[selectorIndex])]
                        selectorIndex += 1
                        groupLeft = 50
                    }
                    groupLeft -= 1
                    let symbol = try decodeSymbol(table)
                    if symbol <= 1 {
                        run += runWeight << symbol
                        runWeight <<= 1
                        guard run <= limit else { throw SevenZipError.damaged("bzip2 run") }
                        continue
                    }
                    if run > 0 {
                        guard count + run <= limit else { throw SevenZipError.damaged("bzip2 block size") }
                        let value = seqToUnseq[Int(list[0])]
                        counts[Int(value)] += run
                        for k in 0..<run { out[count + k] = UInt32(value) }
                        count += run
                        run = 0
                        runWeight = 1
                    }
                    if symbol == endOfBlock { break }
                    guard count < limit else { throw SevenZipError.damaged("bzip2 block size") }
                    let index = symbol - 1
                    let moved = list[index]
                    (list + 1).update(from: list, count: index)
                    list[0] = moved
                    let value = seqToUnseq[Int(moved)]
                    counts[Int(value)] += 1
                    out[count] = UInt32(value)
                    count += 1
                }
            }
            guard origin < count, overrun == 0 else { throw SevenZipError.damaged("bzip2 block") }
            // Inverse BWT: link each position to the next one in the original order.
            var starts = [Int](repeating: 0, count: 256)
            var sum = 0
            for i in 0..<256 {
                starts[i] = sum
                sum += counts[i]
            }
            for i in 0..<count {
                let value = Int(out[i] & 0xFF)
                out[starts[value]] |= UInt32(i) << 8
                starts[value] += 1
            }
            tPos = Int(out[origin] >> 8)
        }
        blockLeft = count
        lastByte = -1
        runLength = 0
        repeatLeft = 0
    }

    @inline(__always)
    private func decodeSymbol(_ table: BZip2Huffman) throws -> Int {
        let peek = bitsPeek(BZip2Huffman.fastBits)
        let entry = table.fast[peek]
        if entry != 0 {
            bitCount -= Int(entry & 0x1F)
            return Int(entry >> 5)
        }
        // Longer code: walk lengths past the fast table.
        var code = 0
        for length in 1...table.maxLength {
            code = code << 1 | bit()
            let first = table.firstCode[length]
            let n = table.lengthCount[length]
            if n > 0, code - first < n, code >= first {
                return Int(table.symbols[table.firstIndex[length] + code - first])
            }
        }
        throw SevenZipError.damaged("bzip2 huffman code")
    }

    @inline(__always)
    private func bitsPeek(_ n: Int) -> Int {
        while bitCount < n {
            let byte: UInt8
            if let b = nextByte() {
                byte = b
            } else {
                // Padding past the end only matters if a code actually uses it; `overrun` is
                // not raised here because the last real codes may sit in the final bits.
                byte = 0
            }
            bitBuffer = bitBuffer << 8 | UInt64(byte)
            bitCount += 8
        }
        return Int((bitBuffer >> UInt64(bitCount - n)) & ((1 << UInt64(n)) - 1))
    }

    // MARK: Output

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        guard remaining > 0, count > 0 else { return 0 }
        let want = min(count, remaining)
        var written = 0
        while written < want {
            if repeatLeft > 0 {
                let n = min(repeatLeft, want - written)
                (buffer + written).initialize(repeating: UInt8(lastByte), count: n)
                written += n
                repeatLeft -= n
                continue
            }
            if blockLeft == 0 {
                if finished { break }
                if try !nextBlock() {
                    finished = true
                    break
                }
                continue
            }
            // Walk the BWT chain.
            var pos = tPos
            var last = lastByte
            var runLength = self.runLength
            var left = blockLeft
            tt.withUnsafeBufferPointer { t in
                while written < want, left > 0 {
                    let entry = t[pos]
                    let value = Int(entry & 0xFF)
                    pos = Int(entry >> 8)
                    left -= 1
                    if runLength == 4 {
                        repeatLeft = value
                        runLength = 0
                        break
                    }
                    if value == last {
                        runLength += 1
                    } else {
                        runLength = 1
                        last = value
                    }
                    buffer[written] = UInt8(value)
                    written += 1
                }
            }
            tPos = pos
            lastByte = last
            self.runLength = runLength
            blockLeft = left
        }
        try input.checkFailure()
        guard written > 0 else { throw SevenZipError.damaged("bzip2 stream ended early") }
        remaining -= written
        return written
    }
}

/// Canonical Huffman decoding tables for one bzip2 coding group.
struct BZip2Huffman {
    static let fastBits = 10
    /// (symbol << 5 | length) for codes up to `fastBits` long; 0 when longer.
    var fast: [UInt32]
    var lengthCount = [Int](repeating: 0, count: 21)
    var firstCode = [Int](repeating: 0, count: 21)
    var firstIndex = [Int](repeating: 0, count: 21)
    var symbols: [UInt16]
    var maxLength = 0

    init(lengths: [UInt8]) throws {
        for l in lengths { lengthCount[Int(l)] += 1 }
        maxLength = Int(lengths.max() ?? 0)
        var code = 0
        var index = 0
        for length in 1...20 {
            firstCode[length] = code
            firstIndex[length] = index
            code += lengthCount[length]
            index += lengthCount[length]
            guard code <= 1 << length else { throw SevenZipError.damaged("bzip2 huffman table") }
            code <<= 1
        }
        var next = firstIndex
        symbols = [UInt16](repeating: 0, count: lengths.count)
        for (symbol, l) in lengths.enumerated() {
            symbols[next[Int(l)]] = UInt16(symbol)
            next[Int(l)] += 1
        }
        let fastSize = 1 << Self.fastBits
        fast = [UInt32](repeating: 0, count: fastSize)
        for length in 1...min(Self.fastBits, 20) where lengthCount[length] > 0 {
            for k in 0..<lengthCount[length] {
                let code = firstCode[length] + k
                let symbol = UInt32(symbols[firstIndex[length] + k])
                let shift = Self.fastBits - length
                let base = code << shift
                for fill in 0..<(1 << shift) { fast[base + fill] = symbol << 5 | UInt32(length) }
            }
        }
    }
}
