import Foundation

/// The RAR 2.9 / 3.x / 4.x decoder ("unpack version 29"): LZ blocks with Huffman tables,
/// PPMd blocks, and filters. RAR 2.9 ships filters as RarVM bytecode; WinRAR only ever wrote
/// six standard programs, which are recognised by length and CRC and run natively here.
/// Any other bytecode is reported as unsupported, as current unrar does.
struct RAR3Decoder {
    enum FilterType: Sendable { case unknown, e8, e8e9, itanium, delta, rgb, audio }

    private struct PendingFilter {
        var blockStart: Int
        var blockLength: Int
        var type: FilterType
        var registers: [UInt32]
        var nextWindow: Bool
    }

    private static let vmMemorySize = 0x40000
    private static let vmMemoryMask = 0x3FFFF
    private static let maxFilters = 1024
    private static let maxPendingFilters = 8192

    private static let lengthBase: [Int] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224]
    private static let lengthBits: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5]
    private static let shortBase: [Int] = [0, 4, 8, 16, 32, 64, 128, 192]
    private static let shortBits: [Int] = [2, 2, 3, 4, 5, 6, 6, 6]
    static let (distanceBase, distanceBits): ([Int], [Int]) = {
        // Bit widths 0 (x4), 1...15 (x2), 16 (x14), 18 (x12): 60 slots reaching 4 MB.
        let counts = [4, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 14, 0, 12]
        var base: [Int] = [], bits: [Int] = []
        var distance = 0
        for (width, count) in counts.enumerated() {
            for _ in 0..<count {
                base.append(distance)
                bits.append(width)
                distance += 1 << width
            }
        }
        return (base, bits)
    }()

    private static let tableSize = 299 + 60 + 17 + 28

    private let storage: RARWindowStorage
    private let window: UnsafeMutablePointer<UInt8>
    private let mask: Int
    private let flushStep: Int
    private var unpPtr = 0
    private var wrPtr = 0
    private var dist0 = 0, dist1 = 0, dist2 = 0, dist3 = 0
    private var lastLength = 0
    private var tablesRead = false
    private var oldTable = [UInt8](repeating: 0, count: RAR3Decoder.tableSize)
    private var bd = RARHuffman(capacity: 20, quickBits: 7)
    private var ld = RARHuffman(capacity: 299, quickBits: 10)
    private var dd = RARHuffman(capacity: 60, quickBits: 7)
    private var ldd = RARHuffman(capacity: 17, quickBits: 7)
    private var rd = RARHuffman(capacity: 28, quickBits: 7)
    private var prevLowDist = 0
    private var lowDistRepCount = 0
    private var isPPMBlock = false
    private var ppm = RARPPMModel()
    private var ppmEscape = 2

    private var filterTypes: [FilterType] = []
    private var oldFilterLengths: [Int] = []
    private var lastFilter = 0
    private var pending: [PendingFilter?] = []
    private var writtenFileSize = 0
    private var vmMemory = [UInt8](repeating: 0, count: RAR3Decoder.vmMemorySize + 4)

    var stopWhenFull = false

    init(windowSize: Int) throws {
        storage = try RARWindowStorage(size: windowSize)
        window = storage.base
        mask = windowSize - 1
        flushStep = max(0x1000, min(windowSize >> 3, 1 << 20))
    }

    mutating func unpack(_ input: UnsafeRawBufferPointer, solid: Bool, output: RAROutput) throws {
        if !solid {
            unpPtr = 0
            wrPtr = 0
            dist0 = 0; dist1 = 0; dist2 = 0; dist3 = 0
            lastLength = 0
            tablesRead = false
            for i in 0..<oldTable.count { oldTable[i] = 0 }
            ppmEscape = 2
            isPPMBlock = false
            ppm.forgetModel()
            filterTypes.removeAll()
            oldFilterLengths.removeAll()
            lastFilter = 0
        }
        pending.removeAll()
        writtenFileSize = 0

        var r = RARBitReader(input)
        if !solid || !tablesRead { try readTables(&r) }

        let win = window
        let mask = self.mask
        var p = unpPtr

        decoding: while true {
            // LZ data ends with its last bit; the range coder reads a few bytes ahead.
            if isPPMBlock ? r.bitPosition > r.count * 8 + 64 : r.bitPosition >= r.count * 8 { break }
            if (p &- wrPtr) & mask >= flushStep {
                unpPtr = p
                try flush(output)
            }

            if isPPMBlock {
                let ch = ppm.decodeChar(&r)
                guard ch >= 0 else { unpPtr = p; throw RARError.damaged("PPMd data") }
                if ch == ppmEscape {
                    let next = ppm.decodeChar(&r)
                    switch next {
                    case 0:
                        try readTables(&r)
                        continue
                    case 2:
                        break decoding
                    case 3:
                        let first = ppm.decodeChar(&r)
                        guard first >= 0 else { throw RARError.damaged("PPMd data") }
                        var length = (first & 7) + 1
                        if length == 7 {
                            let b = ppm.decodeChar(&r)
                            guard b >= 0 else { throw RARError.damaged("PPMd data") }
                            length = b + 7
                        } else if length == 8 {
                            let b1 = ppm.decodeChar(&r), b2 = ppm.decodeChar(&r)
                            guard b1 >= 0, b2 >= 0 else { throw RARError.damaged("PPMd data") }
                            length = b1 * 256 + b2
                        }
                        guard length > 0 else { throw RARError.damaged("empty filter") }
                        var code = [UInt8](repeating: 0, count: length)
                        for i in 0..<length {
                            let b = ppm.decodeChar(&r)
                            guard b >= 0 else { throw RARError.damaged("PPMd data") }
                            code[i] = UInt8(b)
                        }
                        try addFilter(first, code, unpPtr: p)
                        continue
                    case 4:
                        var distance = 0, length = 0
                        for i in 0..<4 {
                            let b = ppm.decodeChar(&r)
                            guard b >= 0 else { throw RARError.damaged("PPMd data") }
                            if i == 3 { length = b } else { distance = (distance << 8) + b }
                        }
                        rarCopyMatch(win, mask, &p, length + 32, distance + 2)
                        continue
                    case 5:
                        let length = ppm.decodeChar(&r)
                        guard length >= 0 else { throw RARError.damaged("PPMd data") }
                        rarCopyMatch(win, mask, &p, length + 4, 1)
                        continue
                    case -1:
                        unpPtr = p
                        throw RARError.damaged("PPMd data")
                    default:
                        break   // An escaped escape character: a literal.
                    }
                }
                win[p] = UInt8(truncatingIfNeeded: ch)
                p = (p &+ 1) & mask
                continue
            }

            let number = ld.decode(&r)
            if number < 256 {
                win[p] = UInt8(truncatingIfNeeded: number)
                p = (p &+ 1) & mask
                continue
            }
            if number >= 271 {
                let slot = number - 271
                var length = Self.lengthBase[slot] + 3
                let lbits = Self.lengthBits[slot]
                if lbits > 0 { length += Int(r.bits(lbits)) }
                let distSlot = dd.decode(&r)
                var distance = Self.distanceBase[distSlot] + 1
                let dbits = Self.distanceBits[distSlot]
                if dbits > 0 {
                    if distSlot > 9 {
                        if dbits > 4 { distance += Int(r.bits(dbits - 4)) << 4 }
                        if lowDistRepCount > 0 {
                            lowDistRepCount -= 1
                            distance += prevLowDist
                        } else {
                            let lowDist = ldd.decode(&r)
                            if lowDist == 16 {
                                lowDistRepCount = 15
                                distance += prevLowDist
                            } else {
                                distance += lowDist
                                prevLowDist = lowDist
                            }
                        }
                    } else {
                        distance += Int(r.bits(dbits))
                    }
                }
                if distance >= 0x2000 {
                    length += 1
                    if distance >= 0x40000 { length += 1 }
                }
                dist3 = dist2; dist2 = dist1; dist1 = dist0; dist0 = distance
                lastLength = length
                rarCopyMatch(win, mask, &p, length, distance)
                continue
            }
            if number == 256 {
                let field = r.peek16()
                var newFile = false
                let newTable: Bool
                if field & 0x8000 != 0 {
                    newTable = true
                    r.skip(1)
                } else {
                    newFile = true
                    newTable = field & 0x4000 != 0
                    r.skip(2)
                }
                tablesRead = !newTable
                if newFile { break }
                try readTables(&r)
                continue
            }
            if number == 257 {
                let first = Int(r.bits(8))
                var length = (first & 7) + 1
                if length == 7 { length = Int(r.bits(8)) + 7 } else if length == 8 { length = Int(r.bits(16)) }
                guard length > 0 else { throw RARError.damaged("empty filter") }
                var code = [UInt8](repeating: 0, count: length)
                for i in 0..<length { code[i] = UInt8(r.bits(8)) }
                guard !r.isOverrun else { break }
                try addFilter(first, code, unpPtr: p)
                continue
            }
            if number == 258 {
                if lastLength != 0 { rarCopyMatch(win, mask, &p, lastLength, dist0) }
                continue
            }
            if number < 263 {
                let distance: Int
                switch number - 259 {
                case 0: distance = dist0
                case 1: distance = dist1; dist1 = dist0
                case 2: distance = dist2; dist2 = dist1; dist1 = dist0
                default: distance = dist3; dist3 = dist2; dist2 = dist1; dist1 = dist0
                }
                dist0 = distance
                let slot = rd.decode(&r)
                var length = Self.lengthBase[slot] + 2
                let lbits = Self.lengthBits[slot]
                if lbits > 0 { length += Int(r.bits(lbits)) }
                lastLength = length
                rarCopyMatch(win, mask, &p, length, distance)
                continue
            }
            // 263...270: short distances with length 2.
            let slot = number - 263
            var distance = Self.shortBase[slot] + 1
            let sbits = Self.shortBits[slot]
            if sbits > 0 { distance += Int(r.bits(sbits)) }
            dist3 = dist2; dist2 = dist1; dist1 = dist0; dist0 = distance
            lastLength = 2
            rarCopyMatch(win, mask, &p, 2, distance)
        }
        unpPtr = p
        try flush(output)
    }

    private mutating func readTables(_ r: inout RARBitReader) throws {
        r.alignToByte()
        guard !r.isNearEnd(8) else { throw RARError.damaged("compressed data ends early") }
        let field = r.peek16()
        if field & 0x8000 != 0 {
            isPPMBlock = true
            guard try ppm.startBlock(&r, escapeChar: &ppmEscape) else {
                throw RARError.damaged("PPMd block without a model")
            }
            return
        }
        isPPMBlock = false
        prevLowDist = 0
        lowDistRepCount = 0
        if field & 0x4000 == 0 { for i in 0..<oldTable.count { oldTable[i] = 0 } }
        r.skip(2)

        var bitLengths = [UInt8](repeating: 0, count: 20)
        rarReadBitLengths(&r, into: &bitLengths)
        bitLengths.withUnsafeBufferPointer { bd.build($0) }
        let size = Self.tableSize
        var table = [UInt8](repeating: 0, count: size)
        var i = 0
        while i < size {
            guard !r.isOverrun else { throw RARError.damaged("compressed data ends inside a table") }
            let n = bd.decode(&r)
            if n < 16 {
                table[i] = UInt8((n + Int(oldTable[i])) & 0xF)
                i += 1
            } else if n < 18 {
                var count = n == 16 ? Int(r.bits(3)) + 3 : Int(r.bits(7)) + 11
                guard i > 0 else { throw RARError.damaged("table repeats before its first length") }
                let previous = table[i - 1]
                while count > 0 && i < size { table[i] = previous; i += 1; count -= 1 }
            } else {
                var count = n == 18 ? Int(r.bits(3)) + 3 : Int(r.bits(7)) + 11
                while count > 0 && i < size { table[i] = 0; i += 1; count -= 1 }
            }
        }
        guard !r.isOverrun else { throw RARError.damaged("compressed data ends inside a table") }
        tablesRead = true
        table.withUnsafeBufferPointer { t in
            ld.build(UnsafeBufferPointer(rebasing: t[0..<299]))
            dd.build(UnsafeBufferPointer(rebasing: t[299..<359]))
            ldd.build(UnsafeBufferPointer(rebasing: t[359..<376]))
            rd.build(UnsafeBufferPointer(rebasing: t[376..<404]))
        }
        oldTable = table
    }

    // MARK: Filters

    /// RarVM's variable-length number: 4, 8, 16 or 32 bits behind a 2-bit tag.
    private static func vmNumber(_ r: inout RARBitReader) -> UInt32 {
        let data = r.peek16()
        switch data & 0xC000 {
        case 0:
            r.skip(6)
            return (data >> 10) & 0xF
        case 0x4000:
            if data & 0x3C00 == 0 {
                r.skip(14)
                return 0xFFFF_FF00 | ((data >> 2) & 0xFF)
            }
            r.skip(10)
            return (data >> 6) & 0xFF
        case 0x8000:
            r.skip(2)
            return r.bits(16)
        default:
            r.skip(2)
            let high = r.bits(16)
            return high << 16 | r.bits(16)
        }
    }

    static func identify(_ code: [UInt8]) -> FilterType {
        guard let first = code.first else { return .unknown }
        var xor: UInt8 = 0
        for b in code.dropFirst() { xor ^= b }
        guard xor == first else { return .unknown }
        let crc = code.withUnsafeBytes { CRC32.update(0, $0) }
        switch (code.count, crc) {
        case (53, 0xAD57_6887): return .e8
        case (57, 0x3CD7_E57E): return .e8e9
        case (120, 0x3769_893F): return .itanium
        case (29, 0x0E06_077D): return .delta
        case (149, 0x1C2C_5DC8): return .rgb
        case (216, 0xBC85_E701): return .audio
        default: return .unknown
        }
    }

    private mutating func addFilter(_ firstByte: Int, _ code: [UInt8], unpPtr p: Int) throws {
        try code.withUnsafeBytes { bytes in
            var r = RARBitReader(bytes)
            var position: Int
            if firstByte & 0x80 != 0 {
                position = Int(Self.vmNumber(&r))
                if position == 0 {
                    filterTypes.removeAll()
                    oldFilterLengths.removeAll()
                    pending.removeAll()
                } else {
                    position -= 1
                }
            } else {
                position = lastFilter
            }
            guard position <= filterTypes.count, position <= oldFilterLengths.count else {
                throw RARError.damaged("filter reference")
            }
            lastFilter = position
            let isNew = position == filterTypes.count
            if isNew {
                guard position < Self.maxFilters else { throw RARError.damaged("too many filters") }
                filterTypes.append(.unknown)
                oldFilterLengths.append(0)
            }
            pending.removeAll { $0 == nil }
            guard pending.count < Self.maxPendingFilters else { throw RARError.damaged("too many filters") }

            var blockStart = Int(Self.vmNumber(&r))
            if firstByte & 0x40 != 0 { blockStart += 258 }
            let blockLength: Int
            if firstByte & 0x20 != 0 {
                blockLength = Int(Self.vmNumber(&r))
                oldFilterLengths[position] = blockLength
            } else {
                blockLength = position < oldFilterLengths.count ? oldFilterLengths[position] : 0
            }
            let nextWindow = wrPtr != p && ((wrPtr &- p) & mask) <= blockStart
            var registers = [UInt32](repeating: 0, count: 7)
            registers[4] = UInt32(truncatingIfNeeded: blockLength)
            if firstByte & 0x10 != 0 {
                let initMask = r.bits(7)
                for i in 0..<7 where initMask & (1 << UInt32(i)) != 0 {
                    registers[i] = Self.vmNumber(&r)
                }
            }
            if isNew {
                let size = Int(Self.vmNumber(&r))
                guard size > 0, size < 0x10000, r.bitPosition / 8 + size <= bytes.count else {
                    throw RARError.damaged("filter code")
                }
                var program = [UInt8](repeating: 0, count: size)
                for i in 0..<size { program[i] = UInt8(r.bits(8)) }
                filterTypes[position] = Self.identify(program)
            }
            pending.append(PendingFilter(blockStart: (blockStart &+ p) & mask, blockLength: blockLength,
                                         type: filterTypes[position], registers: registers, nextWindow: nextWindow))
        }
    }

    private mutating func flush(_ output: RAROutput) throws {
        var writtenBorder = wrPtr
        var writeSize = (unpPtr &- writtenBorder) & mask
        var complete = true
        var i = 0
        scan: while i < pending.count {
            guard let filter = pending[i] else { i += 1; continue }
            if filter.nextWindow {
                pending[i]?.nextWindow = false
                i += 1
                continue
            }
            let blockStart = filter.blockStart
            let blockLength = filter.blockLength
            if ((blockStart &- writtenBorder) & mask) < writeSize {
                if writtenBorder != blockStart {
                    try writeArea(writtenBorder, blockStart, output)
                    writtenBorder = blockStart
                    writeSize = (unpPtr &- writtenBorder) & mask
                }
                if blockLength <= writeSize {
                    let blockEnd = (blockStart + blockLength) & mask
                    let copyLength = min(blockLength, Self.vmMemorySize)
                    let window = self.window
                    let mask = self.mask
                    vmMemory.withUnsafeMutableBufferPointer { memory in
                        let first = min(copyLength, mask + 1 - blockStart)
                        memory.baseAddress!.update(from: window + blockStart, count: first)
                        if first < copyLength { (memory.baseAddress! + first).update(from: window, count: copyLength - first) }
                    }
                    var (offset, size) = try execute(filter, discard: output.discard)
                    pending[i] = nil
                    while i + 1 < pending.count, let next = pending[i + 1], next.blockStart == blockStart,
                          next.blockLength == size, !next.nextWindow {
                        if offset != 0 {
                            vmMemory.withUnsafeMutableBufferPointer { m in
                                let base = m.baseAddress!
                                base.update(from: base + offset, count: size)
                            }
                        }
                        (offset, size) = try execute(next, discard: output.discard)
                        i += 1
                        pending[i] = nil
                    }
                    try vmMemory.withUnsafeBufferPointer { m in
                        try output.write(m.baseAddress! + offset, size)
                    }
                    writtenFileSize += size
                    writtenBorder = blockEnd
                    writeSize = (unpPtr &- writtenBorder) & mask
                } else {
                    for j in i..<pending.count { pending[j]?.nextWindow = false }
                    complete = false
                    break scan
                }
            }
            i += 1
        }
        if complete {
            try writeArea(writtenBorder, unpPtr, output)
            writtenBorder = unpPtr
        } else if ((unpPtr &- writtenBorder) & mask) > mask - 0x2000 {
            // A broken stream is about to overwrite data a filter still waits for.
            pending.removeAll()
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

    /// Runs one standard filter over vmMemory; returns where the result is and how long.
    private mutating func execute(_ filter: PendingFilter, discard: Bool) throws -> (Int, Int) {
        var registers = filter.registers
        registers[6] = UInt32(truncatingIfNeeded: writtenFileSize)
        let dataSize = Int(registers[4])
        let blockSize = dataSize & Self.vmMemoryMask
        let half = Self.vmMemorySize / 2
        return try vmMemory.withUnsafeMutableBufferPointer { m -> (Int, Int) in
            let mem = m.baseAddress!
            switch filter.type {
            case .e8, .e8e9:
                if dataSize <= Self.vmMemorySize && dataSize >= 4 {
                    rarX86Filter(mem, dataSize, fileOffset: registers[6], jumps: filter.type == .e8e9, wrapOffset: false)
                }
                return (0, blockSize)
            case .itanium:
                if dataSize <= Self.vmMemorySize && dataSize >= 21 {
                    Self.itanium(mem, dataSize, fileOffset: registers[6])
                }
                return (0, blockSize)
            case .delta:
                let channels = Int(registers[0])
                let ok = dataSize <= half && channels <= 1024 && channels > 0
                if ok { rarDeltaDecode(source: mem, destination: mem + dataSize, dataSize, channels: channels) }
                return (2 * blockSize > Self.vmMemorySize || !ok ? 0 : blockSize, blockSize)
            case .rgb:
                let width = Int(registers[0]) - 3
                let posR = Int(registers[1])
                let ok = dataSize <= half && dataSize >= 3 && width >= 0 && width <= dataSize && posR <= 2
                if ok { Self.rgb(mem, dataSize, width: width, posR: posR) }
                return (2 * blockSize > Self.vmMemorySize || !ok ? 0 : blockSize, blockSize)
            case .audio:
                let channels = Int(registers[0])
                let ok = dataSize <= half && channels <= 128 && channels > 0
                if ok { Self.audio(mem, dataSize, channels: channels) }
                return (2 * blockSize > Self.vmMemorySize || !ok ? 0 : blockSize, blockSize)
            case .unknown:
                if discard { return (0, blockSize) }
                throw RARError.unsupported("custom RarVM filter")
            }
        }
    }

    private static func itanium(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, fileOffset: UInt32) {
        let masks: [UInt8] = [4, 4, 6, 6, 0, 0, 7, 7, 4, 4, 0, 0, 4, 4, 0, 0]
        func getBits(_ d: UnsafeMutablePointer<UInt8>, _ bitPos: Int, _ count: Int) -> UInt32 {
            let at = bitPos / 8, bit = bitPos & 7
            var field = UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24
            field >>= UInt32(bit)
            return field & (0xFFFF_FFFF >> UInt32(32 - count))
        }
        func setBits(_ d: UnsafeMutablePointer<UInt8>, _ value: UInt32, _ bitPos: Int, _ count: Int) {
            let at = bitPos / 8, bit = bitPos & 7
            var andMask = ~((0xFFFF_FFFF >> UInt32(32 - count)) << UInt32(bit))
            var field = value << UInt32(bit)
            for i in 0..<4 {
                d[at + i] &= UInt8(truncatingIfNeeded: andMask)
                d[at + i] |= UInt8(truncatingIfNeeded: field)
                andMask = (andMask >> 8) | 0xFF00_0000
                field >>= 8
            }
        }
        var offset = fileOffset >> 4
        var pos = 0
        while pos < size - 21 {
            let d = data + pos
            let byte = Int(d[0] & 0x1F) - 0x10
            if byte >= 0 {
                let cmdMask = masks[byte]
                if cmdMask != 0 {
                    for i in 0...2 where cmdMask & (1 << UInt8(i)) != 0 {
                        let start = i * 41 + 5
                        if getBits(d, start + 37, 4) == 5 {
                            let value = getBits(d, start + 13, 20)
                            setBits(d, (value &- offset) & 0xFFFFF, start + 13, 20)
                        }
                    }
                }
            }
            pos += 16
            offset &+= 1
        }
    }

    private static func rgb(_ mem: UnsafeMutablePointer<UInt8>, _ size: Int, width: Int, posR: Int) {
        let dest = mem + size
        var src = 0
        for channel in 0..<3 {
            var previous = 0
            var i = channel
            while i < size {
                var predicted: Int
                if i >= width + 3 {
                    let upper = Int(dest[i - width])
                    let upperLeft = Int(dest[i - width - 3])
                    predicted = previous + upper - upperLeft
                    let pa = abs(predicted - previous), pb = abs(predicted - upper), pc = abs(predicted - upperLeft)
                    if pa <= pb && pa <= pc {
                        predicted = previous
                    } else if pb <= pc {
                        predicted = upper
                    } else {
                        predicted = upperLeft
                    }
                } else {
                    predicted = previous
                }
                previous = (predicted - Int(mem[src])) & 0xFF
                dest[i] = UInt8(previous)
                src += 1
                i += 3
            }
        }
        var i = posR
        while i < size - 2 {
            let g = dest[i + 1]
            dest[i] &+= g
            dest[i + 2] &+= g
            i += 3
        }
    }

    private static func audio(_ mem: UnsafeMutablePointer<UInt8>, _ size: Int, channels: Int) {
        let dest = mem + size
        var src = 0
        for channel in 0..<channels {
            var previousByte: UInt32 = 0
            var previousDelta: Int32 = 0
            var dif = [UInt32](repeating: 0, count: 7)
            var d1: Int32 = 0, d2: Int32 = 0, d3: Int32 = 0
            var k1: Int32 = 0, k2: Int32 = 0, k3: Int32 = 0
            var i = channel
            var byteCount = 0
            while i < size {
                d3 = d2
                d2 = previousDelta &- d1
                d1 = previousDelta
                var predicted = 8 &* previousByte &+ UInt32(bitPattern: k1 &* d1 &+ k2 &* d2 &+ k3 &* d3)
                predicted = (predicted >> 3) & 0xFF
                let current = UInt32(mem[src])
                src += 1
                predicted &-= current
                dest[i] = UInt8(truncatingIfNeeded: predicted)
                previousDelta = Int32(Int8(truncatingIfNeeded: predicted &- previousByte))
                previousByte = predicted
                let d = Int32(Int8(truncatingIfNeeded: current)) << 3
                dif[0] &+= UInt32(abs(d))
                dif[1] &+= UInt32(abs(d &- d1))
                dif[2] &+= UInt32(abs(d &+ d1))
                dif[3] &+= UInt32(abs(d &- d2))
                dif[4] &+= UInt32(abs(d &+ d2))
                dif[5] &+= UInt32(abs(d &- d3))
                dif[6] &+= UInt32(abs(d &+ d3))
                if byteCount & 0x1F == 0 {
                    var minDif = dif[0], numMinDif = 0
                    dif[0] = 0
                    for j in 1..<7 {
                        if dif[j] < minDif { minDif = dif[j]; numMinDif = j }
                        dif[j] = 0
                    }
                    switch numMinDif {
                    case 1: if k1 >= -16 { k1 -= 1 }
                    case 2: if k1 < 16 { k1 += 1 }
                    case 3: if k2 >= -16 { k2 -= 1 }
                    case 4: if k2 < 16 { k2 += 1 }
                    case 5: if k3 >= -16 { k3 -= 1 }
                    case 6: if k3 < 16 { k3 += 1 }
                    default: break
                    }
                }
                i += channels
                byteCount += 1
            }
        }
    }
}
