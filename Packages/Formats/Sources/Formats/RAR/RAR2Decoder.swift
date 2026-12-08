import Foundation

/// The RAR 2.0 decoder ("unpack version 20/26"): LZ with Huffman tables, and an audio mode
/// that predicts up to four interleaved channels. It has no end-of-file marker; the stream
/// is decoded until the file's size is reached.
struct RAR2Decoder {
    private struct AudioState {
        var k = [Int](repeating: 0, count: 5)
        var d1 = 0, d2 = 0, d3 = 0, d4 = 0
        var lastDelta = 0
        var dif = [Int](repeating: 0, count: 11)
        var byteCount = 0
        var lastChar = 0
    }

    private static let mainSize = 298, distSize = 48, repSize = 28, audioSize = 257
    private static let lengthBase: [Int] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224]
    private static let lengthBits: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5]
    private static let shortBase: [Int] = [0, 4, 8, 16, 32, 64, 128, 192]
    private static let shortBits: [Int] = [2, 2, 3, 4, 5, 6, 6, 6]

    private let storage: RARWindowStorage
    private let window: UnsafeMutablePointer<UInt8>
    private let mask: Int
    private let flushStep: Int
    private var unpPtr = 0
    private var wrPtr = 0
    private var oldDist = [Int](repeating: 0, count: 4)
    private var oldDistPtr = 0
    private var lastDist = 0
    private var lastLength = 0
    private var tablesRead = false
    private var oldTable = [UInt8](repeating: 0, count: 257 * 4)
    private var bd = RARHuffman(capacity: 19, quickBits: 7)
    private var ld = RARHuffman(capacity: 298, quickBits: 10)
    private var dd = RARHuffman(capacity: 48, quickBits: 7)
    private var rd = RARHuffman(capacity: 28, quickBits: 7)
    private var md = [RARHuffman](repeating: RARHuffman(capacity: 257, quickBits: 10), count: 4)
    private var audioBlock = false
    private var channels = 1
    private var currentChannel = 0
    private var channelDelta = 0
    private var audio = [AudioState](repeating: AudioState(), count: 4)
    private var remaining = 0

    var stopWhenFull = false

    init(windowSize: Int) throws {
        storage = try RARWindowStorage(size: windowSize)
        window = storage.base
        mask = windowSize - 1
        flushStep = max(0x1000, min(windowSize >> 3, 1 << 20))
    }

    mutating func unpack(_ input: UnsafeRawBufferPointer, solid: Bool, size: Int, output: RAROutput) throws {
        if !solid {
            unpPtr = 0
            wrPtr = 0
            for i in 0..<4 { oldDist[i] = 0 }
            oldDistPtr = 0
            lastDist = 0
            lastLength = 0
            tablesRead = false
            audioBlock = false
            channelDelta = 0
            currentChannel = 0
            channels = 1
            audio = [AudioState](repeating: AudioState(), count: 4)
            for i in 0..<oldTable.count { oldTable[i] = 0 }
        }
        var r = RARBitReader(input)
        if !solid || !tablesRead { try readTables(&r) }
        remaining = size

        let win = window
        let mask = self.mask
        var p = unpPtr
        while remaining > 0 {
            if r.isOverrun { break }
            if (p &- wrPtr) & mask >= flushStep {
                unpPtr = p
                try flush(output)
            }
            if audioBlock {
                let n = md[currentChannel].decode(&r)
                if n == 256 {
                    try readTables(&r)
                    continue
                }
                win[p] = decodeAudio(n)
                p = (p &+ 1) & mask
                currentChannel += 1
                if currentChannel == channels { currentChannel = 0 }
                remaining -= 1
                continue
            }
            let n = ld.decode(&r)
            if n < 256 {
                win[p] = UInt8(n)
                p = (p &+ 1) & mask
                remaining -= 1
                continue
            }
            if n > 269 {
                let slot = n - 270
                var length = Self.lengthBase[slot] + 3
                let lbits = Self.lengthBits[slot]
                if lbits > 0 { length += Int(r.bits(lbits)) }
                let distSlot = dd.decode(&r)
                var distance = RAR3Decoder.distanceBase[distSlot] + 1
                let dbits = RAR3Decoder.distanceBits[distSlot]
                if dbits > 0 { distance += Int(r.bits(dbits)) }
                if distance >= 0x2000 {
                    length += 1
                    if distance >= 0x40000 { length += 1 }
                }
                copy(win, &p, length, distance)
                continue
            }
            if n == 269 {
                try readTables(&r)
                continue
            }
            if n == 256 {
                copy(win, &p, lastLength, lastDist)
                continue
            }
            if n < 261 {
                let distance = oldDist[(oldDistPtr - (n - 256)) & 3]
                let slot = rd.decode(&r)
                var length = Self.lengthBase[slot] + 2
                let lbits = Self.lengthBits[slot]
                if lbits > 0 { length += Int(r.bits(lbits)) }
                if distance >= 0x101 {
                    length += 1
                    if distance >= 0x2000 {
                        length += 1
                        if distance >= 0x40000 { length += 1 }
                    }
                }
                copy(win, &p, length, distance)
                continue
            }
            let slot = n - 261
            var distance = Self.shortBase[slot] + 1
            let sbits = Self.shortBits[slot]
            if sbits > 0 { distance += Int(r.bits(sbits)) }
            copy(win, &p, 2, distance)
        }
        // A table switch may follow the last symbol; solid successors depend on it.
        if !r.isNearEnd(40) {
            if audioBlock {
                if md[currentChannel].decode(&r) == 256 { try? readTables(&r) }
            } else if ld.decode(&r) == 269 {
                try? readTables(&r)
            }
        }
        unpPtr = p
        try flush(output)
    }

    @inline(__always) private mutating func copy(_ win: UnsafeMutablePointer<UInt8>, _ p: inout Int, _ length: Int, _ distance: Int) {
        oldDist[oldDistPtr & 3] = distance
        oldDistPtr += 1
        lastDist = distance
        lastLength = length
        remaining -= length
        rarCopyMatch(win, mask, &p, length, distance)
    }

    private mutating func readTables(_ r: inout RARBitReader) throws {
        guard !r.isNearEnd(8) else { throw RARError.damaged("compressed data ends early") }
        let field = r.peek16()
        audioBlock = field & 0x8000 != 0
        if field & 0x4000 == 0 { for i in 0..<oldTable.count { oldTable[i] = 0 } }
        r.skip(2)
        let tableSize: Int
        if audioBlock {
            channels = Int((field >> 12) & 3) + 1
            if currentChannel >= channels { currentChannel = 0 }
            r.skip(2)
            tableSize = Self.audioSize * channels
        } else {
            tableSize = Self.mainSize + Self.distSize + Self.repSize
        }
        var bitLengths = [UInt8](repeating: 0, count: 19)
        for i in 0..<19 { bitLengths[i] = UInt8(r.bits(4)) }
        bitLengths.withUnsafeBufferPointer { bd.build($0) }
        var table = [UInt8](repeating: 0, count: oldTable.count)
        var i = 0
        while i < tableSize {
            guard !r.isOverrun else { throw RARError.damaged("compressed data ends inside a table") }
            let n = bd.decode(&r)
            if n < 16 {
                table[i] = UInt8((n + Int(oldTable[i])) & 0xF)
                i += 1
            } else if n == 16 {
                var count = Int(r.bits(2)) + 3
                guard i > 0 else { throw RARError.damaged("table repeats before its first length") }
                let previous = table[i - 1]
                while count > 0 && i < tableSize { table[i] = previous; i += 1; count -= 1 }
            } else {
                var count = n == 17 ? Int(r.bits(3)) + 3 : Int(r.bits(7)) + 11
                while count > 0 && i < tableSize { table[i] = 0; i += 1; count -= 1 }
            }
        }
        tablesRead = true
        table.withUnsafeBufferPointer { t in
            if audioBlock {
                for c in 0..<channels {
                    md[c].build(UnsafeBufferPointer(rebasing: t[(c * Self.audioSize)..<((c + 1) * Self.audioSize)]))
                }
            } else {
                ld.build(UnsafeBufferPointer(rebasing: t[0..<298]))
                dd.build(UnsafeBufferPointer(rebasing: t[298..<346]))
                rd.build(UnsafeBufferPointer(rebasing: t[346..<374]))
            }
        }
        oldTable = table
    }

    private mutating func decodeAudio(_ delta: Int) -> UInt8 {
        var v = audio[currentChannel]
        v.byteCount += 1
        v.d4 = v.d3
        v.d3 = v.d2
        v.d2 = v.lastDelta - v.d1
        v.d1 = v.lastDelta
        var predicted = 8 * v.lastChar + v.k[0] * v.d1 + v.k[1] * v.d2 + v.k[2] * v.d3 + v.k[3] * v.d4 + v.k[4] * channelDelta
        predicted = (predicted >> 3) & 0xFF
        let ch = predicted - delta
        let d = Int(Int8(truncatingIfNeeded: delta)) << 3
        v.dif[0] += abs(d)
        v.dif[1] += abs(d - v.d1)
        v.dif[2] += abs(d + v.d1)
        v.dif[3] += abs(d - v.d2)
        v.dif[4] += abs(d + v.d2)
        v.dif[5] += abs(d - v.d3)
        v.dif[6] += abs(d + v.d3)
        v.dif[7] += abs(d - v.d4)
        v.dif[8] += abs(d + v.d4)
        v.dif[9] += abs(d - channelDelta)
        v.dif[10] += abs(d + channelDelta)
        v.lastDelta = Int(Int8(truncatingIfNeeded: ch - v.lastChar))
        channelDelta = v.lastDelta
        v.lastChar = ch
        if v.byteCount & 0x1F == 0 {
            var minDif = v.dif[0], numMinDif = 0
            v.dif[0] = 0
            for i in 1..<11 {
                if v.dif[i] < minDif { minDif = v.dif[i]; numMinDif = i }
                v.dif[i] = 0
            }
            if numMinDif > 0 {
                let k = (numMinDif - 1) / 2
                if numMinDif & 1 == 1 {
                    if v.k[k] >= -16 { v.k[k] -= 1 }
                } else if v.k[k] < 16 {
                    v.k[k] += 1
                }
            }
        }
        audio[currentChannel] = v
        return UInt8(truncatingIfNeeded: ch)
    }

    private mutating func flush(_ output: RAROutput) throws {
        let end = unpPtr
        if end < wrPtr {
            try output.write(window + wrPtr, mask + 1 - wrPtr)
            try output.write(window, end)
        } else if end > wrPtr {
            try output.write(window + wrPtr, end - wrPtr)
        }
        wrPtr = end
        if stopWhenFull && output.isFull { throw RARStopSignal() }
    }
}
