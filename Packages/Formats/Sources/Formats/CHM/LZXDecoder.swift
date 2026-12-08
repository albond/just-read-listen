import Foundation

/// LZX, the compression of Microsoft cabinet and HTML Help files, written from Microsoft's published
/// description of the format.
struct LZXDecoder {
    static let frameSize = 32_768
    static let minimumMatch = 2
    static let literals = 256
    static let lengthSymbols = 249
    static let preSymbols = 20
    static let alignedSymbols = 8

    /// Extra bits and base of each position slot, as the format defines them.
    static let extraBits: [UInt8] = {
        var bits = [UInt8](repeating: 0, count: 52)
        var value: UInt8 = 0
        for slot in stride(from: 0, to: 52, by: 2) {
            bits[slot] = value
            bits[slot + 1] = value
            if slot != 0, value < 17 { value += 1 }
        }
        return bits
    }()

    static let positionBase: [UInt32] = {
        var bases = [UInt32](repeating: 0, count: 52)
        var base: UInt32 = 0
        for slot in 0..<52 {
            bases[slot] = base
            base += 1 << UInt32(extraBits[slot])
        }
        return bases
    }()

    /// Number of position slots for a window of 2^bits bytes.
    static func positionSlots(windowBits: Int) -> Int? {
        switch windowBits {
        case 15: 30
        case 16: 32
        case 17: 34
        case 18: 36
        case 19: 38
        case 20: 42
        case 21: 50
        default: nil
        }
    }

    enum BlockType: UInt32 {
        case verbatim = 1, aligned = 2, uncompressed = 3
    }

    /// Decompresses `outputLength` bytes from `input`, which must begin where the encoder reset its state.
    /// `resetInterval` is the number of frames between resets (0: never); `resetOffsets` gives the input offset of each later reset.
    /// `firstFrame` is the number of the first frame within the whole stream.
    static func decompress(_ input: UnsafeRawBufferPointer, windowBits: Int, outputLength: Int,
                           resetInterval: Int = 0, resetOffsets: [Int] = [], firstFrame: Int = 0) throws -> Data {
        guard outputLength > 0 else { return Data() }
        var state = try State(windowBits: windowBits)
        var output = Data(count: outputLength)
        try output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            try state.run(input, into: destination, resetInterval: resetInterval, resetOffsets: resetOffsets, firstFrame: firstFrame)
        }
        return output
    }

    static func decompress(_ input: Data, windowBits: Int, outputLength: Int, resetInterval: Int = 0,
                           resetOffsets: [Int] = [], firstFrame: Int = 0) throws -> Data {
        try input.withUnsafeBytes {
            try decompress($0, windowBits: windowBits, outputLength: outputLength, resetInterval: resetInterval,
                           resetOffsets: resetOffsets, firstFrame: firstFrame)
        }
    }

    static func damaged(_ what: String) -> FormatError { .damagedEntry("LZX: " + what) }

    // MARK: Decoder state

    struct State {
        let windowSize: Int
        let mask: Int
        let mainSymbols: Int
        var window: [UInt8]
        /// Bytes written since the start, never wrapped; the window index is this masked.
        var position = 0
        var r0: UInt32 = 1, r1: UInt32 = 1, r2: UInt32 = 1
        var main: LZXHuffman
        var length: LZXHuffman
        var aligned: LZXHuffman
        var blockType: BlockType?
        var blockRemaining = 0
        var blockLength = 0
        var headerRead = false
        var translationSize: Int32 = 0

        init(windowBits: Int) throws {
            guard let slots = LZXDecoder.positionSlots(windowBits: windowBits) else {
                throw LZXDecoder.damaged("window of 2^\(windowBits) bytes")
            }
            windowSize = 1 << windowBits
            mask = windowSize - 1
            mainSymbols = LZXDecoder.literals + slots * 8
            window = [UInt8](repeating: 0, count: windowSize)
            main = LZXHuffman(symbols: mainSymbols, tableBits: 11)
            length = LZXHuffman(symbols: LZXDecoder.lengthSymbols, tableBits: 10)
            aligned = LZXHuffman(symbols: LZXDecoder.alignedSymbols, tableBits: 7)
        }

        mutating func reset() {
            r0 = 1; r1 = 1; r2 = 1
            headerRead = false
            blockRemaining = 0
            blockLength = 0
            blockType = nil
            main.clearLengths()
            length.clearLengths()
        }

        mutating func run(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer, resetInterval: Int,
                          resetOffsets: [Int], firstFrame: Int) throws {
            var bits = LZXBits(input)
            let total = output.count
            var produced = 0
            var frame = 0
            while produced < total {
                if frame > 0, resetInterval > 0, frame % resetInterval == 0 {
                    reset()
                    let point = frame / resetInterval - 1
                    if resetOffsets.indices.contains(point) { bits.seek(resetOffsets[point]) }
                }
                if !headerRead {
                    if bits.read(1) == 1 {
                        let high = bits.read(16), low = bits.read(16)
                        translationSize = Int32(bitPattern: high << 16 | low)
                    } else {
                        translationSize = 0
                    }
                    headerRead = true
                }
                let frameSize = min(LZXDecoder.frameSize, total - produced)
                let frameEnd = produced + frameSize
                while position < frameEnd {
                    if blockRemaining == 0 { try readBlockHeader(&bits) }
                    let run = min(blockRemaining, frameEnd - position)
                    let start = position
                    switch blockType {
                    case .verbatim: try decodeCodes(run, aligned: false, &bits)
                    case .aligned: try decodeCodes(run, aligned: true, &bits)
                    case .uncompressed: copyStored(run, &bits)
                    case nil: throw LZXDecoder.damaged("no block")
                    }
                    // A match may run past the end of the run; it is taken from the block all the same.
                    let done = position - start
                    guard done <= blockRemaining else { throw LZXDecoder.damaged("match past the end of a block") }
                    blockRemaining -= done
                    if bits.isExhausted { throw LZXDecoder.damaged("input ends early") }
                }
                bits.alignToWord()
                let frameStart = (produced & mask)
                let destination = output.baseAddress!.advanced(by: produced).assumingMemoryBound(to: UInt8.self)
                window.withUnsafeBufferPointer { source in
                    if frameStart + frameSize <= windowSize {
                        destination.update(from: source.baseAddress!.advanced(by: frameStart), count: frameSize)
                    } else {
                        for index in 0..<frameSize { destination[index] = source[(frameStart + index) & mask] }
                    }
                }
                let globalFrame = firstFrame + frame
                if translationSize != 0, frameSize > 10, globalFrame < 32_768 {
                    LZXDecoder.untranslate(destination, count: frameSize, position: globalFrame * LZXDecoder.frameSize,
                                           size: translationSize)
                }
                produced = frameEnd
                frame += 1
            }
        }

        private mutating func readBlockHeader(_ bits: inout LZXBits) throws {
            if blockType == .uncompressed, blockLength & 1 == 1 { bits.skipBytes(1) }
            guard let type = BlockType(rawValue: bits.read(3)) else { throw LZXDecoder.damaged("block type") }
            let high = bits.read(16), low = bits.read(8)
            blockType = type
            blockLength = Int(high << 8 | low)
            blockRemaining = blockLength
            switch type {
            case .aligned, .verbatim:
                if type == .aligned {
                    for symbol in 0..<LZXDecoder.alignedSymbols { aligned.lengths[symbol] = UInt8(bits.read(3)) }
                    try aligned.build()
                }
                try LZXDecoder.readLengths(&main.lengths, 0, LZXDecoder.literals, &bits)
                try LZXDecoder.readLengths(&main.lengths, LZXDecoder.literals, mainSymbols, &bits)
                try main.build()
                try LZXDecoder.readLengths(&length.lengths, 0, LZXDecoder.lengthSymbols, &bits)
                try length.build()
            case .uncompressed:
                bits.alignForStoredBlock()
                r0 = bits.readStoredWord()
                r1 = bits.readStoredWord()
                r2 = bits.readStoredWord()
            }
        }

        private mutating func copyStored(_ count: Int, _ bits: inout LZXBits) {
            var left = count
            window.withUnsafeMutableBufferPointer { window in
                while left > 0 {
                    let at = position & mask
                    let piece = min(left, windowSize - at)
                    bits.copyBytes(into: window.baseAddress!.advanced(by: at), count: piece)
                    position += piece
                    left -= piece
                }
            }
        }

        /// Decodes literals and matches until at least `count` more bytes are in the window.
        private mutating func decodeCodes(_ count: Int, aligned isAligned: Bool, _ bits: inout LZXBits) throws {
            let target = position + count
            let mask = self.mask
            let windowSize = self.windowSize
            let main = self.main, length = self.length, alignedTree = self.aligned
            var position = self.position
            var r0 = self.r0, r1 = self.r1, r2 = self.r2
            // The window is taken out of the state while it is written, so it is never copied.
            var window = self.window
            self.window = []
            defer {
                self.window = window
                self.position = position
                self.r0 = r0; self.r1 = r1; self.r2 = r2
            }
            let extraBits = LZXDecoder.extraBits
            let positionBase = LZXDecoder.positionBase
            try main.table.withUnsafeBufferPointer { mainTable in
                try window.withUnsafeMutableBufferPointer { windowBuffer in
                    let window = windowBuffer.baseAddress!
                    while position < target {
                        let symbol = try main.decode(&bits, table: mainTable)
                        if symbol < LZXDecoder.literals {
                            window[position & mask] = UInt8(truncatingIfNeeded: symbol)
                            position += 1
                            continue
                        }
                        let element = symbol - LZXDecoder.literals
                        var matchLength = element & 7
                        if matchLength == 7 { matchLength += try length.decode(&bits) }
                        matchLength += LZXDecoder.minimumMatch
                        let slot = element >> 3
                        var offset: UInt32
                        switch slot {
                        case 0:
                            offset = r0
                        case 1:
                            offset = r1
                            r1 = r0
                            r0 = offset
                        case 2:
                            offset = r2
                            r2 = r0
                            r0 = offset
                        default:
                            let extra = Int(extraBits[slot])
                            offset = positionBase[slot] &- 2
                            if isAligned, extra >= 3 {
                                if extra > 3 { offset &+= bits.read(extra - 3) << 3 }
                                offset &+= UInt32(try alignedTree.decode(&bits))
                            } else if extra > 0 {
                                offset &+= bits.read(extra)
                            } else {
                                offset = 1
                            }
                            r2 = r1
                            r1 = r0
                            r0 = offset
                        }
                        let distance = Int(offset)
                        guard distance > 0, distance <= windowSize else { throw LZXDecoder.damaged("match offset") }
                        // Bytes from before the start of the stream are the zeros the window starts with.
                        let from = position - distance
                        let to = position & mask
                        let source = from & mask
                        if from >= 0, source < to, to + matchLength <= windowSize {
                            // Neither end wraps the window: a forward copy, byte by byte since the source
                            // may overlap what it writes.
                            for index in 0..<matchLength { window[to + index] = window[source + index] }
                        } else {
                            for index in 0..<matchLength { window[(to + index) & mask] = window[(from + index) & mask] }
                        }
                        position += matchLength
                    }
                }
            }
        }
    }

    /// Reads the code lengths of symbols `first..<last` coded with a pretree, as differences from the lengths
    /// before them.
    static func readLengths(_ lengths: inout [UInt8], _ first: Int, _ last: Int, _ bits: inout LZXBits) throws {
        var pretree = LZXHuffman(symbols: preSymbols, tableBits: 8)
        for symbol in 0..<preSymbols { pretree.lengths[symbol] = UInt8(bits.read(4)) }
        try pretree.build()
        var index = first
        while index < last {
            let code = try pretree.decode(&bits)
            switch code {
            case 17, 18:
                var run = code == 17 ? Int(bits.read(4)) + 4 : Int(bits.read(5)) + 20
                while run > 0, index < last {
                    lengths[index] = 0
                    index += 1
                    run -= 1
                }
            case 19:
                var run = Int(bits.read(1)) + 4
                let delta = try pretree.decode(&bits)
                guard delta <= 16 else { throw damaged("code lengths") }
                let value = UInt8((Int(lengths[index]) - delta + 17) % 17)
                while run > 0, index < last {
                    lengths[index] = value
                    index += 1
                    run -= 1
                }
            default:
                lengths[index] = UInt8((Int(lengths[index]) - code + 17) % 17)
                index += 1
            }
        }
    }

    /// Undoes Intel E8 call translation on one frame: the four bytes after an E8 byte were turned from a
    /// relative into an absolute address by the encoder.
    static func untranslate(_ data: UnsafeMutablePointer<UInt8>, count: Int, position: Int, size: Int32) {
        let end = count - 10
        var index = 0
        var current = Int32(truncatingIfNeeded: position)
        while index < end {
            if data[index] != 0xE8 {
                index += 1
                current &+= 1
                continue
            }
            let at = index + 1
            let absolute = Int32(bitPattern: UInt32(data[at]) | UInt32(data[at + 1]) << 8 | UInt32(data[at + 2]) << 16 | UInt32(data[at + 3]) << 24)
            if absolute >= -current, absolute < size {
                let relative = absolute >= 0 ? absolute &- current : absolute &+ size
                let value = UInt32(bitPattern: relative)
                data[at] = UInt8(truncatingIfNeeded: value)
                data[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
                data[at + 2] = UInt8(truncatingIfNeeded: value >> 16)
                data[at + 3] = UInt8(truncatingIfNeeded: value >> 24)
            }
            index += 5
            current &+= 5
        }
    }
}

/// The LZX bit stream: 16-bit little-endian words, read from the high bit down. Past the end of the input it
/// reads zeros, as the last frame of a stream may ask for a few bits more than were written; `isExhausted`
/// says when it has gone too far for that.
struct LZXBits {
    private let base: UnsafePointer<UInt8>?
    private let count: Int
    /// The next byte to load into the buffer.
    private(set) var offset = 0
    private var buffer: UInt64 = 0
    /// Bits of `buffer` not yet read, in its low end.
    private var available = 0

    init(_ input: UnsafeRawBufferPointer) {
        base = input.baseAddress?.assumingMemoryBound(to: UInt8.self)
        count = input.count
    }

    var isExhausted: Bool { offset > count + 16 }

    @inline(__always)
    private mutating func refill() {
        while available <= 48 {
            var word: UInt64 = 0
            if let base {
                if offset + 1 < count {
                    word = UInt64(base[offset]) | UInt64(base[offset + 1]) << 8
                } else if offset < count {
                    word = UInt64(base[offset])
                }
            }
            offset += 2
            buffer = buffer << 16 | word
            available += 16
        }
    }

    /// The next `count` bits (at most 32) without taking them.
    @inline(__always)
    mutating func peek(_ count: Int) -> UInt32 {
        if available < count { refill() }
        return UInt32(truncatingIfNeeded: (buffer >> UInt64(available - count)) & ((1 << UInt64(count)) - 1))
    }

    @inline(__always)
    mutating func skip(_ count: Int) { available -= count }

    @inline(__always)
    mutating func read(_ count: Int) -> UInt32 {
        guard count > 0 else { return 0 }
        let value = peek(count)
        available -= count
        return value
    }

    /// Drops what is left of the word being read, so the next read starts on a word.
    mutating func alignToWord() {
        available -= available & 15
    }

    /// Before an uncompressed block the stream is padded with 1 to 16 bits to a word, and the block itself is
    /// read byte by byte; the words already loaded but not read are given back.
    mutating func alignForStoredBlock() {
        if available & 15 != 0 {
            available -= available & 15
        } else if available >= 16 {
            available -= 16
        } else {
            offset += 2
        }
        offset -= available / 8
        available = 0
        buffer = 0
    }

    /// Starts reading again at a byte offset, with nothing buffered.
    mutating func seek(_ newOffset: Int) {
        offset = max(0, newOffset)
        available = 0
        buffer = 0
    }

    /// Skips bytes of an uncompressed block; only valid while nothing is buffered.
    mutating func skipBytes(_ count: Int) {
        offset += count
    }

    mutating func readStoredWord() -> UInt32 {
        var value: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            if let base, offset < count { value |= UInt32(base[offset]) << UInt32(shift) }
            offset += 1
        }
        return value
    }

    mutating func copyBytes(into destination: UnsafeMutablePointer<UInt8>, count wanted: Int) {
        let real = max(0, min(wanted, count - offset))
        if real > 0, let base { destination.update(from: base.advanced(by: offset), count: real) }
        if real < wanted { destination.advanced(by: real).update(repeating: 0, count: wanted - real) }
        offset += wanted
    }
}

/// A canonical Huffman code as LZX sends it: only the code lengths, codes given in order of length and then
/// of symbol. Short codes are found in one table lookup; longer ones are counted out from the first code of
/// each length.
struct LZXHuffman {
    let symbols: Int
    let tableBits: Int
    var lengths: [UInt8]
    /// For each value of the first `tableBits` bits: the symbol in the high bits and the code length in the low
    /// byte, or 0 when the code is longer than the table.
    var table: [UInt32]
    private var firstCode = [Int](repeating: 0, count: 18)
    private var countOf = [Int](repeating: 0, count: 18)
    private var firstIndex = [Int](repeating: 0, count: 18)
    private var sorted: [UInt16]
    private(set) var isEmpty = true

    init(symbols: Int, tableBits: Int) {
        self.symbols = symbols
        self.tableBits = tableBits
        lengths = [UInt8](repeating: 0, count: symbols)
        table = [UInt32](repeating: 0, count: 1 << tableBits)
        sorted = [UInt16](repeating: 0, count: symbols)
    }

    mutating func clearLengths() {
        for index in lengths.indices { lengths[index] = 0 }
        isEmpty = true
    }

    /// Builds the decoding tables from `lengths`. A code with no symbols at all is allowed, since a block may
    /// have no long matches; one that gives out more codes than there are bit patterns is not.
    mutating func build() throws {
        for index in 0..<18 { countOf[index] = 0 }
        for length in lengths where length > 0 {
            guard length <= 16 else { throw LZXDecoder.damaged("code length") }
            countOf[Int(length)] += 1
        }
        var space = 0
        for length in 1...16 { space += countOf[length] << (16 - length) }
        guard space <= 1 << 16 else { throw LZXDecoder.damaged("code lengths") }
        isEmpty = space == 0
        var code = 0
        var index = 0
        for length in 1...16 {
            code = (code + (length > 1 ? countOf[length - 1] : 0)) << (length > 1 ? 1 : 0)
            firstCode[length] = code
            firstIndex[length] = index
            index += countOf[length]
        }
        for slot in table.indices { table[slot] = 0 }
        var next = firstCode
        var place = firstIndex
        for symbol in 0..<symbols {
            let length = Int(lengths[symbol])
            guard length > 0 else { continue }
            let assigned = next[length]
            next[length] += 1
            sorted[place[length]] = UInt16(symbol)
            place[length] += 1
            if length <= tableBits {
                let shift = tableBits - length
                let start = assigned << shift
                let entry = UInt32(symbol) << 8 | UInt32(length)
                for slot in start..<(start + (1 << shift)) { table[slot] = entry }
            }
        }
    }

    @inline(__always)
    func decode(_ bits: inout LZXBits) throws -> Int {
        try table.withUnsafeBufferPointer { try decode(&bits, table: $0) }
    }

    @inline(__always)
    func decode(_ bits: inout LZXBits, table: UnsafeBufferPointer<UInt32>) throws -> Int {
        let peeked = Int(bits.peek(16))
        let entry = table[peeked >> (16 - tableBits)]
        if entry != 0 {
            bits.skip(Int(entry & 0xFF))
            return Int(entry >> 8)
        }
        return try decodeLong(peeked, &bits)
    }

    private func decodeLong(_ peeked: Int, _ bits: inout LZXBits) throws -> Int {
        var length = tableBits + 1
        while length <= 16 {
            let code = peeked >> (16 - length)
            let rank = code - firstCode[length]
            if rank >= 0, rank < countOf[length] {
                bits.skip(length)
                return Int(sorted[firstIndex[length] + rank])
            }
            length += 1
        }
        throw LZXDecoder.damaged(isEmpty ? "code from an empty tree" : "unknown code")
    }
}
