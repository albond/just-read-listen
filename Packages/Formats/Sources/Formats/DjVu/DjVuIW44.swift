import CoreGraphics
import Foundation

/// One channel of an IW44 picture: wavelet coefficients in blocks of 32 x 32, refined bit plane by bit plane as
/// slices arrive. A block keeps its 1024 coefficients as 64 buckets of 16 in the order of the format (coarse to
/// fine), and a bucket is stored only once a coefficient in it turns up.
final class IW44Plane: @unchecked Sendable {
    // Unchecked: a plane is written only while its picture is decoded, before the picture is shared; after that
    // it is only read.
    static let zero: UInt8 = 1, active: UInt8 = 2, new: UInt8 = 4, unknown: UInt8 = 8

    /// The first bucket and the number of buckets of the ten bands.
    static let bands: [(start: Int, count: Int)] = [(0, 1), (1, 1), (2, 1), (3, 1), (4, 4), (8, 4), (12, 4), (16, 16), (32, 16), (48, 16)]
    static let startQuant: [Int] = [0x004000, 0x008000, 0x008000, 0x010000, 0x010000, 0x010000, 0x020000, 0x020000,
                                    0x020000, 0x040000, 0x040000, 0x040000, 0x080000, 0x040000, 0x040000, 0x080000]

    /// Where coefficient n of a block sits in it, as y * 32 + x: the bits of n alternate between x and y, the
    /// lowest ones for the coarsest scale.
    static let place: [Int] = (0..<1024).map { n in
        var x = 0, y = 0
        for level in 0..<5 {
            x |= ((n >> (2 * level)) & 1) << (4 - level)
            y |= ((n >> (2 * level + 1)) & 1) << (4 - level)
        }
        return y * 32 + x
    }

    let width: Int
    let height: Int
    let blocksWide: Int
    let blocksHigh: Int
    private(set) var coefficientCount: Int
    private(set) var bucketCount: Int
    /// The coefficients, block after block, `perBlock` a block in the format's order: 1024, or fewer once the plane
    /// is compacted to the finest scale it is rebuilt at.
    private(set) var coefficients: UnsafeMutablePointer<Int16>
    private(set) var perBlock = 1024
    /// The finest subsample the coefficients kept can rebuild: 1 unless compacted.
    private(set) var finest = 1
    /// Which buckets of 16 coefficients hold anything yet.
    private(set) var stored: UnsafeMutablePointer<Bool>

    private let quantLo = UnsafeMutablePointer<Int>.allocate(capacity: 16)
    private let quantHi = UnsafeMutablePointer<Int>.allocate(capacity: 10)
    private var band = 0
    private var bit = 1
    private let startContexts = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
    private let bucketContexts = UnsafeMutablePointer<UInt8>.allocate(capacity: 80)
    private var mantissaContext: UInt8 = 0
    private var rootContext: UInt8 = 0
    private let coefficientState = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private let bucketState = UnsafeMutablePointer<UInt8>.allocate(capacity: 16)

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        blocksWide = (width + 31) / 32
        blocksHigh = (height + 31) / 32
        coefficientCount = blocksWide * blocksHigh * 1024
        bucketCount = blocksWide * blocksHigh * 64
        coefficients = .allocate(capacity: coefficientCount)
        coefficients.initialize(repeating: 0, count: coefficientCount)
        stored = .allocate(capacity: bucketCount)
        stored.initialize(repeating: false, count: bucketCount)
        let q = Self.startQuant
        for (i, value) in [q[0], q[1], q[2], q[3], q[4], q[4], q[4], q[4], q[5], q[5], q[5], q[5], q[6], q[6], q[6], q[6]].enumerated() {
            quantLo[i] = value
        }
        quantHi[0] = 0
        for i in 1..<10 { quantHi[i] = q[6 + i] }
        startContexts.initialize(repeating: 0, count: 32)
        bucketContexts.initialize(repeating: 0, count: 80)
        coefficientState.initialize(repeating: 0, count: 256)
        bucketState.initialize(repeating: 0, count: 16)
    }

    deinit {
        coefficients.deallocate()
        stored.deallocate()
        quantLo.deallocate()
        quantHi.deallocate()
        startContexts.deallocate()
        bucketContexts.deallocate()
        coefficientState.deallocate()
        bucketState.deallocate()
    }

    var byteCount: Int { coefficientCount * 2 + bucketCount }

    /// Keeps only the coefficients a rebuild at `subsample` (2, 4 ...) or coarser needs: the first 1024 / subsample²
    /// of each block, which hold the scales that coarse. No more slices are decoded afterwards. Called once the
    /// picture is complete, before it is shared.
    func compact(finest subsample: Int) {
        var s = 1
        while s * 2 <= min(max(subsample, 1), 16) { s *= 2 }
        let keep = 1024 / (s * s)
        guard keep < perBlock else { return }
        let blocks = blocksWide * blocksHigh
        let kept = UnsafeMutablePointer<Int16>.allocate(capacity: blocks * keep)
        for block in 0..<blocks { (kept + block * keep).initialize(from: coefficients + block * perBlock, count: keep) }
        coefficients.deallocate()
        coefficients = kept
        coefficientCount = blocks * keep
        perBlock = keep
        finest = s
        // Which buckets hold anything matters only while slices are decoded.
        stored.deallocate()
        stored = .allocate(capacity: 1)
        stored.initialize(to: false)
        bucketCount = 1
        bit = -1
    }
    /// Every bit plane was decoded: more slices add nothing.
    var finished: Bool { bit < 0 }

    /// Decodes one slice: one band of one bit plane, over every block.
    func decodeSlice(_ zp: inout ZPDecoder) {
        guard bit >= 0, perBlock == 1024 else { return }
        if !isNullSlice() {
            let (start, count) = Self.bands[band]
            let blocks = blocksWide * blocksHigh
            for block in 0..<blocks {
                if zp.exhausted { break }
                decodeBuckets(&zp, block: block, first: start, count: count)
            }
        }
        band += 1
        if band >= Self.bands.count {
            band = 0
            bit += 1
            if quantHi[Self.bands.count - 1] == 0 {
                bit = -1
                return
            }
            for i in 0..<16 { quantLo[i] >>= 1 }
            for i in 0..<10 { quantHi[i] >>= 1 }
        }
    }

    private func isNullSlice() -> Bool {
        if band == 0 {
            var null = true
            for i in 0..<16 {
                let threshold = quantLo[i]
                coefficientState[i] = Self.zero
                if threshold > 0 && threshold < 0x8000 {
                    coefficientState[i] = Self.unknown
                    null = false
                }
            }
            return null
        }
        let threshold = quantHi[band]
        return !(threshold > 0 && threshold < 0x8000)
    }

    private func prepare(block: Int, first: Int, count: Int) -> UInt8 {
        var all: UInt8 = 0
        let base = block * 1024
        if first > 0 {
            for bucket in 0..<count {
                var state: UInt8 = 0
                let index = block * 64 + first + bucket
                if !stored[index] {
                    state = Self.unknown
                } else {
                    let offset = base + (first + bucket) * 16
                    for i in 0..<16 {
                        let c: UInt8 = coefficients[offset + i] != 0 ? Self.active : Self.unknown
                        coefficientState[bucket * 16 + i] = c
                        state |= c
                    }
                }
                bucketState[bucket] = state
                all |= state
            }
        } else {
            if !stored[block * 64] {
                all = Self.unknown
            } else {
                for i in 0..<16 {
                    var c = coefficientState[i]
                    if c != Self.zero {
                        c = coefficients[base + i] != 0 ? Self.active : Self.unknown
                    }
                    coefficientState[i] = c
                    all |= c
                }
            }
            bucketState[0] = all
        }
        return all
    }

    private func decodeBuckets(_ zp: inout ZPDecoder, block: Int, first: Int, count: Int) {
        var all = prepare(block: block, first: first, count: count)
        let base = block * 1024
        // Is anything new in this band of the block?
        if count < 16 || all & Self.active != 0 {
            all |= Self.new
        } else if all & Self.unknown != 0 {
            if zp.decode(&rootContext) == 1 { all |= Self.new }
        }
        // Which buckets have something new?
        if all & Self.new != 0 {
            for bucket in 0..<count where bucketState[bucket] & Self.unknown != 0 {
                var context = 0
                if band > 0 {
                    // The four coefficients one scale up, in the bucket that holds them.
                    let k = (first + bucket) << 2
                    let parent = k >> 4
                    if stored[block * 64 + parent] {
                        let offset = base + parent * 16 + (k & 15)
                        if coefficients[offset] != 0 { context += 1 }
                        if coefficients[offset + 1] != 0 { context += 1 }
                        if coefficients[offset + 2] != 0 { context += 1 }
                        if context < 3 && coefficients[offset + 3] != 0 { context += 1 }
                    }
                }
                if all & Self.active != 0 { context |= 4 }
                if zp.decode(&bucketContexts[band * 8 + context]) == 1 { bucketState[bucket] |= Self.new }
            }
        }
        // Coefficients that become non-zero.
        if all & Self.new != 0 {
            var threshold = quantHi[band]
            for bucket in 0..<count where bucketState[bucket] & Self.new != 0 {
                let index = block * 64 + first + bucket
                let offset = base + (first + bucket) * 16
                let states = bucket * 16
                if !stored[index] {
                    stored[index] = true
                    if first == 0 {
                        for i in 0..<16 where coefficientState[states + i] != Self.zero { coefficientState[states + i] = Self.unknown }
                    } else {
                        for i in 0..<16 { coefficientState[states + i] = Self.unknown }
                    }
                }
                var gotcha = 0
                for i in 0..<16 where coefficientState[states + i] & Self.unknown != 0 { gotcha += 1 }
                for i in 0..<16 where coefficientState[states + i] & Self.unknown != 0 {
                    if band == 0 { threshold = quantLo[i] }
                    var context = min(gotcha, 7)
                    if bucketState[bucket] & Self.active != 0 { context |= 8 }
                    if zp.decode(&startContexts[context]) == 1 {
                        coefficientState[states + i] |= Self.new
                        let half = threshold >> 1
                        let value = threshold + half - (half >> 2)
                        coefficients[offset + i] = Int16(truncatingIfNeeded: zp.decodeIW() == 1 ? -value : value)
                    }
                    if coefficientState[states + i] & Self.new != 0 {
                        gotcha = 0
                    } else if gotcha > 0 {
                        gotcha -= 1
                    }
                }
            }
        }
        // One more bit of the coefficients already known.
        if all & Self.active != 0 {
            var threshold = quantHi[band]
            for bucket in 0..<count where bucketState[bucket] & Self.active != 0 {
                let offset = base + (first + bucket) * 16
                let states = bucket * 16
                for i in 0..<16 where coefficientState[states + i] & Self.active != 0 {
                    let signed = Int(coefficients[offset + i])
                    var value = abs(signed)
                    if band == 0 { threshold = quantLo[i] }
                    if value <= 3 * threshold {
                        value += threshold >> 2
                        if zp.decode(&mantissaContext) == 1 {
                            value += threshold >> 1
                        } else {
                            value = value - threshold + (threshold >> 1)
                        }
                    } else {
                        if zp.decodeIW() == 1 {
                            value += threshold >> 1
                        } else {
                            value = value - threshold + (threshold >> 1)
                        }
                    }
                    coefficients[offset + i] = Int16(truncatingIfNeeded: signed > 0 ? value : -value)
                }
            }
        }
    }

    /// The channel's samples at one in `subsample` pixels each way (1, 2, 4, 8 or 16), signed around zero, rows
    /// from the bottom up as the format counts them. Coarser samples come from fewer steps of the inverse
    /// wavelet transform, so a small picture costs little.
    func samples(subsample: Int) -> (width: Int, height: Int, values: [Int8]) {
        let found = samples(subsample: subsample, rows: nil)
        return (found.width, found.height, found.values)
    }

    /// Blocks rebuilt beyond the rows asked for, each way: the inverse transform carries a sample at most 186 pixels
    /// (6 × (16 + 8 + 4 + 2 + 1)) at full size, so rows further in than this from the edge of what is rebuilt come
    /// out exactly as when the whole channel is.
    static let marginBlocks = 6

    /// The samples of some rows only (`rows`, from the bottom up, at the subsample; all when nil): only the blocks
    /// under them and a margin round them are rebuilt, so a band of a large picture costs about its own size. The
    /// values hold `rows` alone, `first` being the row the first of them is.
    func samples(subsample: Int, rows: Range<Int>?) -> (width: Int, height: Int, first: Int, values: [Int8]) {
        var s = 1
        while s * 2 <= min(max(subsample, finest), 16) { s *= 2 }
        let w = (width - 1) / s + 1, h = (height - 1) / s + 1
        let wanted = (rows ?? 0..<h).clamped(to: 0..<h)
        guard !wanted.isEmpty else { return (w, h, wanted.lowerBound, []) }
        let blockGrid = 32 / s
        // The block rows rebuilt: those under the rows wanted and a margin, in whole blocks, so the scales line up.
        let firstBlock = max(0, wanted.lowerBound / blockGrid - Self.marginBlocks)
        let endBlock = min(blocksHigh, (wanted.upperBound + blockGrid - 1) / blockGrid + Self.marginBlocks)
        let origin = firstBlock * blockGrid
        // The rows of the picture in that stretch; it ends where the picture does only when it reaches the top.
        let rebuilt = min(h, endBlock * blockGrid) - origin
        let gridWide = (blocksWide * 32) / s, gridHigh = (endBlock - firstBlock) * blockGrid
        var grid = [Int16](repeating: 0, count: gridWide * gridHigh)
        let mask = s - 1
        // Only the coefficients on positions a multiple of `s` each way matter; they are the first ones of a block.
        let used = min(1024 / (s * s), perBlock)
        grid.withUnsafeMutableBufferPointer { g in
            let c = coefficients
            for by in firstBlock..<endBlock {
                for bx in 0..<blocksWide {
                    let block = by * blocksWide + bx
                    let base = block * perBlock
                    let origin = ((by - firstBlock) * blockGrid) * gridWide + bx * blockGrid
                    for n in 0..<used {
                        let value = c[base + n]
                        if value == 0 { continue }
                        let spot = Self.place[n]
                        let x = spot & 31, y = spot >> 5
                        if x & mask != 0 || y & mask != 0 { continue }
                        g[origin + (y / s) * gridWide + x / s] = value
                    }
                }
            }
            IW44Transform.backward(g.baseAddress!, width: w, height: rebuilt, rowSize: gridWide, from: 16 / s)
        }
        var values = [Int8](repeating: 0, count: w * wanted.count)
        grid.withUnsafeBufferPointer { g in
            values.withUnsafeMutableBufferPointer { out in
                for y in wanted {
                    let row = (y - origin) * gridWide, outRow = (y - wanted.lowerBound) * w
                    for x in 0..<w {
                        let v = (Int(g[row + x]) + 32) >> 6
                        out[outRow + x] = Int8(max(-128, min(127, v)))
                    }
                }
            }
        }
        return (w, h, wanted.lowerBound, values)
    }
}

/// The inverse of the IW44 wavelet transform: lifting steps of the Deslauriers-Dubuc (4, 4) interpolating
/// wavelet, columns then rows at each scale from the coarsest down.
enum IW44Transform {
    /// Runs the scales `from` (16 for full size), `from / 2` ... down to 1 on samples one apart.
    static func backward(_ p: UnsafeMutablePointer<Int16>, width: Int, height: Int, rowSize: Int, from: Int) {
        var scale = from
        while scale >= 1 {
            vertical(p, width: width, height: height, rowSize: rowSize, scale: scale)
            horizontal(p, width: width, height: height, rowSize: rowSize, scale: scale)
            scale >>= 1
        }
    }

    private static func vertical(_ p: UnsafeMutablePointer<Int16>, width: Int, height: Int, rowSize: Int, scale: Int) {
        let n = (height - 1) / scale + 1
        guard n > 1 else { return }
        let s = scale * rowSize
        func row(_ k: Int) -> UnsafeMutablePointer<Int16>? { k >= 0 && k < n ? p + k * s : nil }
        // Undo the update of the even rows; rows past the edges count as zero.
        for k in stride(from: 0, to: n, by: 2) {
            let q = p + k * s
            if let m1 = row(k - 1), let p1 = row(k + 1), let m3 = row(k - 3), let p3 = row(k + 3) {
                var x = 0
                while x < width {
                    let a = Int(m1[x]) + Int(p1[x]), b = Int(m3[x]) + Int(p3[x])
                    q[x] = Int16(truncatingIfNeeded: Int(q[x]) - ((a * 9 - b + 16) >> 5))
                    x += scale
                }
            } else {
                let m1 = row(k - 1), p1 = row(k + 1), m3 = row(k - 3), p3 = row(k + 3)
                var x = 0
                while x < width {
                    let a = Int(m1?[x] ?? 0) + Int(p1?[x] ?? 0), b = Int(m3?[x] ?? 0) + Int(p3?[x] ?? 0)
                    q[x] = Int16(truncatingIfNeeded: Int(q[x]) - ((a * 9 - b + 16) >> 5))
                    x += scale
                }
            }
        }
        // Undo the prediction of the odd rows; near the edges it is the mean of the two rows beside, or the row before.
        for k in stride(from: 1, to: n, by: 2) {
            let q = p + k * s
            let m1 = p + (k - 1) * s
            if k >= 3 && k + 3 < n {
                let p1 = p + (k + 1) * s, m3 = p + (k - 3) * s, p3 = p + (k + 3) * s
                var x = 0
                while x < width {
                    let a = Int(m1[x]) + Int(p1[x]), b = Int(m3[x]) + Int(p3[x])
                    q[x] = Int16(truncatingIfNeeded: Int(q[x]) + ((a * 9 - b + 8) >> 4))
                    x += scale
                }
            } else {
                let p1 = k + 1 < n ? p + (k + 1) * s : m1
                var x = 0
                while x < width {
                    q[x] = Int16(truncatingIfNeeded: Int(q[x]) + ((Int(m1[x]) + Int(p1[x]) + 1) >> 1))
                    x += scale
                }
            }
        }
    }

    private static func horizontal(_ p: UnsafeMutablePointer<Int16>, width: Int, height: Int, rowSize: Int, scale: Int) {
        let n = (width - 1) / scale + 1
        guard n > 1 else { return }
        for y in stride(from: 0, to: height, by: scale) {
            let q = p + y * rowSize
            @inline(__always) func at(_ k: Int) -> Int { k >= 0 && k < n ? Int(q[k * scale]) : 0 }
            var k = 0
            while k < n {
                let a: Int, b: Int
                if k >= 3 && k + 3 < n {
                    a = Int(q[(k - 1) * scale]) + Int(q[(k + 1) * scale])
                    b = Int(q[(k - 3) * scale]) + Int(q[(k + 3) * scale])
                } else {
                    a = at(k - 1) + at(k + 1)
                    b = at(k - 3) + at(k + 3)
                }
                q[k * scale] = Int16(truncatingIfNeeded: Int(q[k * scale]) - ((a * 9 - b + 16) >> 5))
                k += 2
            }
            k = 1
            while k < n {
                let value: Int
                if k >= 3 && k + 3 < n {
                    let a = Int(q[(k - 1) * scale]) + Int(q[(k + 1) * scale])
                    let b = Int(q[(k - 3) * scale]) + Int(q[(k + 3) * scale])
                    value = (a * 9 - b + 8) >> 4
                } else {
                    let before = Int(q[(k - 1) * scale])
                    value = (before + (k + 1 < n ? Int(q[(k + 1) * scale]) : before) + 1) >> 1
                }
                q[k * scale] = Int16(truncatingIfNeeded: Int(q[k * scale]) + value)
                k += 2
            }
        }
    }
}

/// A picture in IW44 (the BG44 and FG44 layers of a page, or a PM44/BM44 file): grey, or colour as luminance and
/// two chroma channels, built up chunk by chunk.
struct IW44Image: Sendable {
    private(set) var width = 0
    private(set) var height = 0
    private(set) var isColour = false
    private var luma: IW44Plane?
    private var blue: IW44Plane?
    private var red: IW44Plane?
    private var chromaDelay = 0
    private var chromaHalf = true
    private var slice = 0
    private var serial = 0

    init() {}

    var isEmpty: Bool { luma == nil }
    var byteCount: Int { (luma?.byteCount ?? 0) + (blue?.byteCount ?? 0) + (red?.byteCount ?? 0) }

    /// Adds one chunk: the first one carries the size and kind of the picture, which may not pass `limit`.
    mutating func decode(chunk bytes: [UInt8], limit: (width: Int, height: Int) = (16_384, 16_384)) throws {
        var reader = ByteReader(bytes)
        let number = try reader.u8()
        let slices = try reader.u8()
        if number == 0 {
            guard luma == nil else { throw PageBookError.damaged }
            let major = try reader.u8()
            _ = try reader.u8()
            let w = try reader.u16(), h = try reader.u16()
            let delay = reader.remaining > 0 ? try reader.u8() : 0
            guard major & 0x7f == 1, w > 0, h > 0, w <= limit.width, h <= limit.height, w * h <= 1 << 26 else { throw PageBookError.damaged }
            width = w
            height = h
            isColour = major & 0x80 == 0
            chromaDelay = delay & 0x7f
            chromaHalf = delay & 0x80 == 0
            luma = IW44Plane(width: w, height: h)
            if isColour {
                blue = IW44Plane(width: w, height: h)
                red = IW44Plane(width: w, height: h)
            }
        } else {
            guard luma != nil, number == serial + 1 else { throw PageBookError.damaged }
        }
        serial = number
        guard let y = luma else { throw PageBookError.damaged }
        var zp = ZPDecoder(Array(bytes[reader.position...]))
        for _ in 0..<slices {
            y.decodeSlice(&zp)
            if isColour && slice >= chromaDelay {
                blue!.decodeSlice(&zp)
                red!.decodeSlice(&zp)
            }
            slice += 1
            if zp.exhausted { throw PageBookError.damaged }
            if y.finished && (!isColour || blue!.finished) { break }
        }
    }

    /// Keeps only what a rebuild at `subsample` or coarser needs (see `IW44Plane.compact`); chroma kept at half size
    /// is never rebuilt finer than half size. Call once the picture is complete.
    func compact(finest subsample: Int) {
        luma?.compact(finest: subsample)
        let chroma = chromaHalf ? max(2, subsample) : subsample
        blue?.compact(finest: chroma)
        red?.compact(finest: chroma)
    }

    /// The subsample a rebuild asked at `subsample` is made at: a power of two, no finer than the coefficients kept.
    func subsample(_ subsample: Int) -> Int {
        var s = 1
        while s * 2 <= min(max(subsample, luma?.finest ?? 1), 16) { s *= 2 }
        return s
    }

    /// The size of the picture rebuilt at a subsample.
    func size(subsample: Int) -> (width: Int, height: Int) {
        var s = 1
        while s * 2 <= min(max(subsample, luma?.finest ?? 1), 16) { s *= 2 }
        return ((width - 1) / s + 1, (height - 1) / s + 1)
    }

    /// The picture at one in `subsample` pixels, as RGB rows from the top down (three bytes a pixel), or grey (one).
    /// The bytes are written once, into memory a picture can be made from without copying them again. `rows` (from
    /// the top, at the subsample) rebuilds only those rows; the picture is then as high as they are.
    func pixels(subsample asked: Int, rows: Range<Int>? = nil) -> (width: Int, height: Int, bytesPerPixel: Int, bytes: PixelBuffer)? {
        guard let luma else { return nil }
        // No finer than the coefficients kept.
        var subsample = 1
        while subsample * 2 <= min(max(asked, luma.finest), 16) { subsample *= 2 }
        let full = size(subsample: subsample)
        let band = (rows ?? 0..<full.height).clamped(to: 0..<full.height)
        guard !band.isEmpty else { return nil }
        // The rows from the bottom up, as the format counts them.
        let up = (full.height - band.upperBound)..<(full.height - band.lowerBound)
        let y = luma.samples(subsample: subsample, rows: up)
        let w = y.width, h = y.height, count = band.count
        if !isColour {
            let bytes = PixelBuffer(count: w * count)
            let out = bytes.pointer
            y.values.withUnsafeBufferPointer { values in
                for row in band {
                    let from = (h - 1 - row - y.first) * w, to = (row - band.lowerBound) * w
                    for x in 0..<w { out[to + x] = UInt8(127 - Int(values[from + x])) }
                }
            }
            return (w, count, 1, bytes)
        }
        // Chroma kept at half size is rebuilt at half size and spread over two pixels each way.
        let chromaStep = chromaHalf && subsample < 2 ? 2 : 1
        let chromaFull = (h - 1) / chromaStep + 1
        let chromaRows = (up.lowerBound / chromaStep)..<((up.upperBound - 1) / chromaStep + 1)
        let cb = blue!.samples(subsample: subsample * chromaStep, rows: chromaRows)
        let cr = red!.samples(subsample: subsample * chromaStep, rows: chromaRows)
        let bytes = PixelBuffer(count: w * count * 3)
        let out = bytes.pointer
        let lastChroma = min(cb.height, chromaFull) - 1
        for row in band {
            let source = h - 1 - row
            let chromaRow = (min(source / chromaStep, lastChroma) - cb.first) * cb.width
            let lumaRow = (source - y.first) * w
            for x in 0..<w {
                let yy = Int(y.values[lumaRow + x])
                let cx = min(x / chromaStep, cb.width - 1)
                let b = Int(cb.values[chromaRow + cx]), r = Int(cr.values[chromaRow + cx])
                let t1 = b >> 2
                let t2 = r + (r >> 1)
                let t3 = yy + 128 - t1
                let o = ((row - band.lowerBound) * w + x) * 3
                out[o] = UInt8(max(0, min(255, yy + 128 + t2)))
                out[o + 1] = UInt8(max(0, min(255, t3 - (t2 >> 1))))
                out[o + 2] = UInt8(max(0, min(255, t3 + (b << 1))))
            }
        }
        return (w, count, 3, bytes)
    }
}

/// Bytes of a rebuilt picture, owned by this object and never changed once written: a CGImage is made straight
/// from them, and keeps them alive for as long as it lives.
final class PixelBuffer: @unchecked Sendable {
    // @unchecked: written only by the one function that makes it, read only afterwards.
    let pointer: UnsafeMutablePointer<UInt8>
    let count: Int

    init(count: Int) {
        self.count = max(count, 0)
        pointer = .allocate(capacity: max(count, 1))
        pointer.initialize(repeating: 0, count: max(count, 1))
    }

    deinit { pointer.deallocate() }

    subscript(index: Int) -> UInt8 { pointer[index] }

    /// A provider of the bytes for a CGImage, without a copy.
    func provider() -> CGDataProvider? {
        let info = Unmanaged.passRetained(self).toOpaque()
        return CGDataProvider(dataInfo: info, data: pointer, size: count) { info, _, _ in
            if let info { Unmanaged<PixelBuffer>.fromOpaque(info).release() }
        }
    }
}
