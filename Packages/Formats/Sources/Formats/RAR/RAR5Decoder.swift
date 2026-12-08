import Foundation

/// The RAR 5 (and RAR 7, "version 1") LZ decoder: Huffman-coded literals and matches over a
/// sliding window, plus the four RAR 5 filters (DELTA, x86 CALL, x86 CALL/JMP, ARM BL).
/// One value decodes one solid stream; files in a solid archive are fed in order.
struct RAR5Decoder {
    private struct Filter {
        var blockStart: Int
        var blockLength: Int
        var type: UInt8
        var channels: Int
        var nextWindow: Bool
    }

    private struct BlockHeader {
        var endBit: Int
        var next: Int
        var isLast: Bool
        var hasTables: Bool
    }

    private static let filterDelta: UInt8 = 0, filterE8: UInt8 = 1, filterE8E9: UInt8 = 2, filterARM: UInt8 = 3
    private static let filterNone: UInt8 = 255
    private static let maxFilters = 8192
    private static let maxFilterBlock = 0x40_0000

    private let storage: RARWindowStorage
    private let window: UnsafeMutablePointer<UInt8>
    private let mask: Int
    private let flushStep: Int
    private var unpPtr = 0
    private var wrPtr = 0
    private var dist0 = 0, dist1 = 0, dist2 = 0, dist3 = 0
    private var lastLength = 0
    private var tablesRead = false
    private var extendedDistances = false
    private var bd = RARHuffman(capacity: 20, quickBits: 7)
    private var ld = RARHuffman(capacity: 306, quickBits: 10)
    private var dd = RARHuffman(capacity: 80, quickBits: 7)
    private var ldd = RARHuffman(capacity: 16, quickBits: 7)
    private var rd = RARHuffman(capacity: 44, quickBits: 7)
    private var filters: [Filter] = []
    private var writtenFileSize = 0
    private var filterMemory: [UInt8] = []
    private var filterOutput: [UInt8] = []
    /// When set, decoding stops (by throwing RARStopSignal) once the output holds all it wants.
    var stopWhenFull = false

    init(windowSize: Int) throws {
        storage = try RARWindowStorage(size: windowSize)
        window = storage.base
        mask = windowSize - 1
        flushStep = max(0x1000, min(windowSize >> 3, 1 << 20))
    }

    /// Decodes one file's packed data. `solid` keeps the window, tables and distances of the
    /// previous file; `extendedDistances` is RAR 7's larger distance alphabet.
    mutating func unpack(_ input: UnsafeRawBufferPointer, solid: Bool, extendedDistances: Bool,
                         output: RAROutput) throws {
        if !solid {
            unpPtr = 0
            wrPtr = 0
            dist0 = 0; dist1 = 0; dist2 = 0; dist3 = 0
            lastLength = 0
            tablesRead = false
        }
        self.extendedDistances = extendedDistances
        filters.removeAll(keepingCapacity: true)
        writtenFileSize = 0

        var r = RARBitReader(input)
        guard input.count > 0 else { throw RARError.damaged("empty compressed data") }
        var block = try readBlockHeader(&r)
        if block.hasTables { try readTables(&r) }
        guard tablesRead else { throw RARError.damaged("compressed data without Huffman tables") }

        let win = window
        let mask = self.mask
        var p = unpPtr

        while true {
            if r.bitPosition >= block.endBit {
                if block.isLast { break }
                r.seek(toByte: block.next)
                block = try readBlockHeader(&r)
                if block.hasTables { try readTables(&r) }
                continue
            }
            if r.isOverrun { unpPtr = p; throw RARError.damaged("compressed data ends early") }
            if (p &- wrPtr) & mask >= flushStep {
                unpPtr = p
                try flush(output)
            }

            let slot = ld.decode(&r)
            if slot < 256 {
                win[p] = UInt8(truncatingIfNeeded: slot)
                p = (p &+ 1) & mask
                continue
            }
            if slot >= 262 {
                var length = slotToLength(&r, slot - 262)
                let distSlot = dd.decode(&r)
                var distance = 1
                var dbits = 0
                if distSlot < 4 {
                    distance += distSlot
                } else {
                    dbits = distSlot / 2 - 1
                    distance += (2 | (distSlot & 1)) << dbits
                }
                if dbits > 0 {
                    if dbits >= 4 {
                        if dbits > 4 { distance += r.wideBits(dbits - 4) << 4 }
                        distance += ldd.decode(&r)
                    } else {
                        distance += Int(r.bits(dbits))
                    }
                }
                if distance > 0x100 {
                    length += 1
                    if distance > 0x2000 {
                        length += 1
                        if distance > 0x40000 { length += 1 }
                    }
                }
                dist3 = dist2; dist2 = dist1; dist1 = dist0; dist0 = distance
                lastLength = length
                rarCopyMatch(win, mask, &p, length, distance)
                continue
            }
            if slot == 256 {
                try readFilter(&r, unpPtr: p, output: output)
                continue
            }
            if slot == 257 {
                if lastLength != 0 { rarCopyMatch(win, mask, &p, lastLength, dist0) }
                continue
            }
            // 258...261: one of the last four distances.
            let distance: Int
            switch slot - 258 {
            case 0: distance = dist0
            case 1: distance = dist1; dist1 = dist0
            case 2: distance = dist2; dist2 = dist1; dist1 = dist0
            default: distance = dist3; dist3 = dist2; dist2 = dist1; dist1 = dist0
            }
            dist0 = distance
            let length = slotToLength(&r, rd.decode(&r))
            lastLength = length
            rarCopyMatch(win, mask, &p, length, distance)
        }
        unpPtr = p
        try flush(output)
    }

    @inline(__always) private func slotToLength(_ r: inout RARBitReader, _ slot: Int) -> Int {
        if slot < 8 { return slot + 2 }
        let lbits = slot / 4 - 1
        return 2 + ((4 | (slot & 3)) << lbits) + Int(r.bits(lbits))
    }

    private func readBlockHeader(_ r: inout RARBitReader) throws -> BlockHeader {
        r.alignToByte()
        guard !r.isNearEnd(16) else { throw RARError.damaged("compressed data ends early") }
        let flags = Int(r.bits(8))
        let byteCount = ((flags >> 3) & 3) + 1
        guard byteCount < 4 else { throw RARError.damaged("bad block header") }
        let bitSize = (flags & 7) + 1
        let saved = Int(r.bits(8))
        var size = 0
        for i in 0..<byteCount { size |= Int(r.bits(8)) << (i * 8) }
        let check = (0x5A ^ flags ^ size ^ (size >> 8) ^ (size >> 16)) & 0xFF
        guard check == saved else { throw RARError.damaged("block header checksum") }
        let start = r.bitPosition / 8
        guard start + size <= r.count else { throw RARError.damaged("block is larger than the data") }
        return BlockHeader(endBit: (start + size - 1) * 8 + bitSize, next: start + size,
                           isLast: flags & 0x40 != 0, hasTables: flags & 0x80 != 0)
    }

    private mutating func readTables(_ r: inout RARBitReader) throws {
        var bitLengths = [UInt8](repeating: 0, count: 20)
        rarReadBitLengths(&r, into: &bitLengths)
        bitLengths.withUnsafeBufferPointer { bd.build($0) }
        let dc = extendedDistances ? 80 : 64
        let tableSize = 306 + dc + 16 + 44
        var table = [UInt8](repeating: 0, count: tableSize)
        var i = 0
        while i < tableSize {
            guard !r.isOverrun else { throw RARError.damaged("compressed data ends inside a table") }
            let n = bd.decode(&r)
            if n < 16 {
                table[i] = UInt8(n)
                i += 1
            } else if n < 18 {
                var count = n == 16 ? Int(r.bits(3)) + 3 : Int(r.bits(7)) + 11
                guard i > 0 else { throw RARError.damaged("table repeats before its first length") }
                let previous = table[i - 1]
                while count > 0 && i < tableSize { table[i] = previous; i += 1; count -= 1 }
            } else {
                var count = n == 18 ? Int(r.bits(3)) + 3 : Int(r.bits(7)) + 11
                while count > 0 && i < tableSize { table[i] = 0; i += 1; count -= 1 }
            }
        }
        guard !r.isOverrun else { throw RARError.damaged("compressed data ends inside a table") }
        table.withUnsafeBufferPointer { t in
            ld.build(UnsafeBufferPointer(rebasing: t[0..<306]))
            dd.build(UnsafeBufferPointer(rebasing: t[306..<(306 + dc)]))
            ldd.build(UnsafeBufferPointer(rebasing: t[(306 + dc)..<(322 + dc)]))
            rd.build(UnsafeBufferPointer(rebasing: t[(322 + dc)..<(366 + dc)]))
        }
        tablesRead = true
    }

    private mutating func readFilter(_ r: inout RARBitReader, unpPtr p: Int, output: RAROutput) throws {
        func filterData(_ r: inout RARBitReader) -> Int {
            let byteCount = Int(r.bits(2)) + 1
            var value = 0
            for i in 0..<byteCount { value |= Int(r.bits(8)) << (i * 8) }
            return value
        }
        let start = filterData(&r)
        var length = filterData(&r)
        let type = UInt8(r.bits(3))
        var channels = 0
        if type == Self.filterDelta { channels = Int(r.bits(5)) + 1 }
        if length > Self.maxFilterBlock { length = 0 }
        guard type <= Self.filterARM else { return }   // Types RAR 5 never writes.

        if filters.count >= Self.maxFilters {
            unpPtr = p
            try flush(output)
            if filters.count >= Self.maxFilters { filters.removeAll() }
        }
        let nextWindow = wrPtr != p && ((wrPtr &- p) & mask) <= start
        filters.append(Filter(blockStart: (start &+ p) & mask, blockLength: length, type: type,
                              channels: channels, nextWindow: nextWindow))
    }

    // MARK: Output

    private mutating func flush(_ output: RAROutput) throws {
        var writtenBorder = wrPtr
        let fullWriteSize = (unpPtr &- writtenBorder) & mask
        var writeSizeLeft = fullWriteSize
        var notAllProcessed = false
        var i = 0
        while i < filters.count {
            defer { i += 1 }
            if filters[i].type == Self.filterNone { continue }
            if filters[i].nextWindow {
                if ((filters[i].blockStart &- wrPtr) & mask) <= fullWriteSize { filters[i].nextWindow = false }
                continue
            }
            let blockStart = filters[i].blockStart
            let blockLength = filters[i].blockLength
            if ((blockStart &- writtenBorder) & mask) < writeSizeLeft {
                if writtenBorder != blockStart {
                    try writeArea(writtenBorder, blockStart, output)
                    writtenBorder = blockStart
                    writeSizeLeft = (unpPtr &- writtenBorder) & mask
                }
                if blockLength <= writeSizeLeft {
                    if blockLength > 0 {
                        let blockEnd = (blockStart + blockLength) & mask
                        try applyFilter(i, output)
                        writtenFileSize += blockLength
                        writtenBorder = blockEnd
                        writeSizeLeft = (unpPtr &- writtenBorder) & mask
                    }
                    filters[i].type = Self.filterNone
                } else {
                    notAllProcessed = true
                    for j in i..<filters.count where filters[j].type != Self.filterNone { filters[j].nextWindow = false }
                    break
                }
            }
        }
        filters.removeAll { $0.type == Self.filterNone }
        if !notAllProcessed {
            try writeArea(writtenBorder, unpPtr, output)
            writtenBorder = unpPtr
        }
        // A broken stream can pin the write position behind a filter that never completes;
        // never let unwritten data reach the far side of the ring.
        if ((unpPtr &- writtenBorder) & mask) > mask - 0x2000 {
            filters.removeAll()
            try writeArea(writtenBorder, unpPtr, output)
            writtenBorder = unpPtr
        }
        wrPtr = writtenBorder
        if stopWhenFull && output.isFull { throw RARStopSignal() }
    }

    private mutating func writeArea(_ start: Int, _ end: Int, _ output: RAROutput) throws {
        if end < start {
            try output.write(window + start, mask + 1 - start)
            try output.write(window, end)
            writtenFileSize += mask + 1 - start + end
        } else if end > start {
            try output.write(window + start, end - start)
            writtenFileSize += end - start
        }
    }

    private mutating func applyFilter(_ index: Int, _ output: RAROutput) throws {
        let filter = filters[index]
        let length = filter.blockLength
        if filterMemory.count < length { filterMemory = [UInt8](repeating: 0, count: length) }
        let window = self.window
        let start = filter.blockStart
        let firstPart = min(length, mask + 1 - start)
        let fileOffset = UInt32(truncatingIfNeeded: writtenFileSize)
        try filterMemory.withUnsafeMutableBufferPointer { memory in
            let data = memory.baseAddress!
            data.update(from: window + start, count: firstPart)
            if firstPart < length { (data + firstPart).update(from: window, count: length - firstPart) }
            switch filter.type {
            case Self.filterE8, Self.filterE8E9:
                rarX86Filter(data, length, fileOffset: fileOffset, jumps: filter.type == Self.filterE8E9, wrapOffset: true)
                try output.write(data, length)
            case Self.filterARM:
                var pos = 0
                while pos + 3 < length {
                    let d = data + pos
                    if d[3] == 0xEB {
                        var offset = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16
                        offset &-= (fileOffset &+ UInt32(truncatingIfNeeded: pos)) / 4
                        d[0] = UInt8(truncatingIfNeeded: offset)
                        d[1] = UInt8(truncatingIfNeeded: offset >> 8)
                        d[2] = UInt8(truncatingIfNeeded: offset >> 16)
                    }
                    pos += 4
                }
                try output.write(data, length)
            case Self.filterDelta:
                if filterOutput.count < length { filterOutput = [UInt8](repeating: 0, count: length) }
                try filterOutput.withUnsafeMutableBufferPointer { out in
                    let dst = out.baseAddress!
                    rarDeltaDecode(source: data, destination: dst, length, channels: filter.channels)
                    try output.write(dst, length)
                }
            default:
                try output.write(data, length)
            }
        }
    }
}

// MARK: - Shared LZ helpers

/// Copies a match inside the ring window; overlapping copies repeat the pattern, as LZ77 needs.
@inline(__always)
func rarCopyMatch(_ win: UnsafeMutablePointer<UInt8>, _ mask: Int, _ p: inout Int, _ length: Int, _ distance: Int) {
    var dst = p
    if length <= 0 { return }
    if distance > mask {
        // Further back than the window reaches: before the start of the stream, so zeros.
        // (The window is either the dictionary or larger than the whole stream.)
        for _ in 0..<length {
            win[dst] = 0
            dst = (dst + 1) & mask
        }
        p = dst
        return
    }
    var src = (p &- distance) & mask
    if dst + length <= mask && src + length <= mask && distance >= 8 {
        var left = length
        let raw = UnsafeMutableRawPointer(win)
        while left >= 8 {
            let v = raw.loadUnaligned(fromByteOffset: src, as: UInt64.self)
            raw.storeBytes(of: v, toByteOffset: dst, as: UInt64.self)
            src += 8; dst += 8; left -= 8
        }
        while left > 0 {
            win[dst] = win[src]
            src += 1; dst += 1; left -= 1
        }
        p = dst
    } else if dst + length <= mask && src + length <= mask {
        for _ in 0..<length {
            win[dst] = win[src]
            src += 1; dst += 1
        }
        p = dst
    } else {
        for _ in 0..<length {
            win[dst] = win[src]
            src = (src + 1) & mask
            dst = (dst + 1) & mask
        }
        p = dst
    }
}

/// Undoes the x86 CALL (E8) or CALL/JMP (E8, E9) address transform. RAR 5 wraps the
/// position at 16 MB, RAR 2.9 does not.
func rarX86Filter(_ data: UnsafeMutablePointer<UInt8>, _ length: Int, fileOffset: UInt32, jumps: Bool, wrapOffset: Bool) {
    let fileSize: UInt32 = 0x100_0000
    let second: UInt8 = jumps ? 0xE9 : 0xE8
    var pos = 0
    while pos + 4 < length {
        let byte = data[pos]
        pos += 1
        if byte == 0xE8 || byte == second {
            var offset = UInt32(truncatingIfNeeded: pos) &+ fileOffset
            if wrapOffset { offset %= fileSize }
            let d = data + pos
            let address = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
            var store: UInt32?
            if address & 0x8000_0000 != 0 {
                if (address &+ offset) & 0x8000_0000 == 0 { store = address &+ fileSize }
            } else if (address &- fileSize) & 0x8000_0000 != 0 {
                store = address &- offset
            }
            if let store {
                d[0] = UInt8(truncatingIfNeeded: store)
                d[1] = UInt8(truncatingIfNeeded: store >> 8)
                d[2] = UInt8(truncatingIfNeeded: store >> 16)
                d[3] = UInt8(truncatingIfNeeded: store >> 24)
            }
            pos += 4
        }
    }
}

/// Undoes the byte-delta filter: the source holds each channel's deltas one after another.
func rarDeltaDecode(source: UnsafePointer<UInt8>, destination: UnsafeMutablePointer<UInt8>, _ length: Int, channels: Int) {
    guard channels > 0 else { return }
    var src = 0
    for channel in 0..<channels {
        var previous: UInt8 = 0
        var dst = channel
        while dst < length {
            previous &-= source[src]
            destination[dst] = previous
            src += 1
            dst += channels
        }
    }
}
