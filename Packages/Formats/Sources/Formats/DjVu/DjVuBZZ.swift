import Foundation

/// BZZ, the general compression of DjVu (directories, hidden text, outlines, annotations, palettes): blocks of a
/// Burrows-Wheeler transform whose symbols are ranked by a move-to-front list with frequencies and coded with ZP.
enum BZZ {
    /// The largest block the format allows.
    static let maxBlock = 4096 * 1024

    /// Decodes a whole BZZ stream. `limit` caps what it may grow to, so a hostile file cannot fill memory.
    static func decode(_ data: [UInt8], limit: Int = 64 << 20) throws -> [UInt8] {
        guard !data.isEmpty else { throw PageBookError.damaged }
        var zp = ZPDecoder(data)
        var output: [UInt8] = []
        while true {
            try Task.checkCancellation()
            let size = raw(&zp, bits: 24)
            if zp.exhausted { throw PageBookError.damaged }
            if size == 0 { break }
            guard size <= maxBlock, output.count + size <= limit else { throw PageBookError.damaged }
            try decodeBlock(&zp, size: size, into: &output)
        }
        return output
    }

    private static func raw(_ zp: inout ZPDecoder, bits: Int) -> Int {
        var n = 1
        let m = 1 << bits
        while n < m { n = (n << 1) | zp.decodeRaw() }
        return n - m
    }

    private static func binary(_ zp: inout ZPDecoder, _ contexts: UnsafeMutablePointer<UInt8>, base: Int, bits: Int) -> Int {
        // The contexts of a group of `bits` bits are base+1 ... base+2^bits-1, a binary tree.
        var n = 1
        let m = 1 << bits
        while n < m { n = (n << 1) | zp.decode(&contexts[base + n]) }
        return n - m
    }

    private static func decodeBlock(_ zp: inout ZPDecoder, size: Int, into output: inout [UInt8]) throws {
        var speed = 0
        if zp.decodeRaw() == 1 {
            speed += 1
            if zp.decodeRaw() == 1 { speed += 1 }
        }
        var mtf = [UInt8](0...255)
        var freq: [UInt32] = [0, 0, 0, 0]
        var fadd: UInt32 = 4
        let contexts = UnsafeMutablePointer<UInt8>.allocate(capacity: 300)
        contexts.initialize(repeating: 0, count: 300)
        defer { contexts.deallocate() }
        var block = [UInt8](repeating: 0, count: size)
        var marker = -1
        var rank = 3
        for i in 0..<size {
            let id = min(2, rank)
            var base = 0
            if zp.decode(&contexts[base + id]) == 1 {
                rank = 0
            } else {
                base += 3
                if zp.decode(&contexts[base + id]) == 1 {
                    rank = 1
                } else {
                    base += 3
                    rank = -1
                    // Groups of 2, 4, ... 128 ranks, each a flag and a binary number.
                    for bits in 1...7 {
                        if zp.decode(&contexts[base]) == 1 {
                            rank = (1 << bits) + binary(&zp, contexts, base: base, bits: bits)
                            break
                        }
                        base += 1 << bits
                    }
                    if rank < 0 {
                        // The end-of-block marker.
                        rank = 256
                        block[i] = 0
                        marker = i
                        continue
                    }
                }
            }
            let symbol = mtf[rank]
            block[i] = symbol
            // Move the symbol forward by how often it was seen lately.
            fadd = fadd &+ (fadd >> UInt32(speed))
            if fadd > 0x1000_0000 {
                fadd >>= 24
                for k in 0..<4 { freq[k] >>= 24 }
            }
            var fc = fadd
            if rank < 4 { fc = fc &+ freq[rank] }
            var k = rank
            while k >= 4 {
                mtf[k] = mtf[k - 1]
                k -= 1
            }
            while k > 0 && fc >= freq[k - 1] {
                mtf[k] = mtf[k - 1]
                freq[k] = freq[k - 1]
                k -= 1
            }
            mtf[k] = symbol
            freq[k] = fc
        }
        if zp.exhausted { throw PageBookError.damaged }
        guard marker >= 1, marker < size else { throw PageBookError.damaged }
        // Undo the Burrows-Wheeler transform.
        var count = [Int](repeating: 0, count: 256)
        var position = [UInt32](repeating: 0, count: size)
        for i in 0..<size where i != marker {
            let c = Int(block[i])
            position[i] = (UInt32(c) << 24) | UInt32(count[c] & 0xffffff)
            count[c] += 1
        }
        var last = 1
        for c in 0..<256 {
            let n = count[c]
            count[c] = last
            last += n
        }
        let start = output.count
        output.append(contentsOf: repeatElement(0, count: size - 1))
        var i = 0
        var left = size - 1
        while left > 0 {
            let n = position[i]
            let c = Int(n >> 24)
            left -= 1
            output[start + left] = UInt8(c)
            i = count[c] + Int(n & 0xffffff)
            guard i < size else { throw PageBookError.damaged }
        }
        guard i == marker else { throw PageBookError.damaged }
    }
}
