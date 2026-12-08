import Foundation

/// BLAKE2s (RFC 7693) with the tree parameters BLAKE2sp needs.
struct RARBlake2s {
    private static let iv: [UInt32] = [0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A,
                                       0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19]
    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    private var h: [UInt32]
    private var counter: UInt64 = 0
    private var buffer = [UInt8](repeating: 0, count: 64)
    private var buffered = 0
    private let lastNode: Bool

    /// A tree node: fanout 8, depth 2, 32-byte digests, as BLAKE2sp uses them.
    init(nodeOffset: Int, nodeDepth: Int, lastNode: Bool) {
        self.lastNode = lastNode
        h = Self.iv
        h[0] ^= 32 | 8 << 16 | 2 << 24      // digest length, no key, fanout, depth
        h[2] ^= UInt32(truncatingIfNeeded: nodeOffset)
        h[3] ^= UInt32(nodeDepth) << 16 | 32 << 24   // node depth, inner length
    }

    /// Plain sequential BLAKE2s-256.
    init() {
        lastNode = false
        h = Self.iv
        h[0] ^= 32 | 1 << 16 | 1 << 24
    }

    @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }

    private mutating func compress(_ block: UnsafePointer<UInt8>, final: Bool) {
        let counter = self.counter
        let flagLast = lastNode
        h.withUnsafeMutableBufferPointer { state in
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 32) { scratch in
                let m = scratch.baseAddress!
                let v = m + 16
                for i in 0..<16 {
                    let p = block + i * 4
                    m[i] = UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24
                }
                for i in 0..<8 {
                    v[i] = state[i]
                    v[i + 8] = Self.iv[i]
                }
                v[12] ^= UInt32(truncatingIfNeeded: counter)
                v[13] ^= UInt32(truncatingIfNeeded: counter >> 32)
                if final {
                    v[14] = ~v[14]
                    if flagLast { v[15] = ~v[15] }
                }
                @inline(__always) func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
                    v[a] = v[a] &+ v[b] &+ x
                    v[d] = Self.rotr(v[d] ^ v[a], 16)
                    v[c] = v[c] &+ v[d]
                    v[b] = Self.rotr(v[b] ^ v[c], 12)
                    v[a] = v[a] &+ v[b] &+ y
                    v[d] = Self.rotr(v[d] ^ v[a], 8)
                    v[c] = v[c] &+ v[d]
                    v[b] = Self.rotr(v[b] ^ v[c], 7)
                }
                Self.sigma.withUnsafeBufferPointer { table in
                    for round in 0..<10 {
                        let s = table[round]
                        g(0, 4, 8, 12, m[s[0]], m[s[1]])
                        g(1, 5, 9, 13, m[s[2]], m[s[3]])
                        g(2, 6, 10, 14, m[s[4]], m[s[5]])
                        g(3, 7, 11, 15, m[s[6]], m[s[7]])
                        g(0, 5, 10, 15, m[s[8]], m[s[9]])
                        g(1, 6, 11, 12, m[s[10]], m[s[11]])
                        g(2, 7, 8, 13, m[s[12]], m[s[13]])
                        g(3, 4, 9, 14, m[s[14]], m[s[15]])
                    }
                }
                for i in 0..<8 { state[i] ^= v[i] ^ v[i + 8] }
            }
        }
    }

    /// Adds bytes. The last block waits in the buffer, since it is compressed differently.
    mutating func update(_ p: UnsafePointer<UInt8>, _ count: Int) {
        var p = p
        var left = count
        while left > 0 {
            if buffered == 64 {
                counter &+= 64
                buffer.withUnsafeBufferPointer { compress($0.baseAddress!, final: false) }
                buffered = 0
            }
            let take = min(left, 64 - buffered)
            buffer.withUnsafeMutableBufferPointer { (b: inout UnsafeMutableBufferPointer<UInt8>) in
                (b.baseAddress! + buffered).update(from: p, count: take)
            }
            buffered += take
            p += take
            left -= take
        }
    }

    mutating func finish() -> [UInt8] {
        counter &+= UInt64(buffered)
        for i in buffered..<64 { buffer[i] = 0 }
        buffer.withUnsafeBufferPointer { compress($0.baseAddress!, final: true) }
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            out[i * 4] = UInt8(truncatingIfNeeded: h[i])
            out[i * 4 + 1] = UInt8(truncatingIfNeeded: h[i] >> 8)
            out[i * 4 + 2] = UInt8(truncatingIfNeeded: h[i] >> 16)
            out[i * 4 + 3] = UInt8(truncatingIfNeeded: h[i] >> 24)
        }
        return out
    }
}

/// BLAKE2sp: eight BLAKE2s leaves take 64-byte blocks in turn; a root hashes their digests.
/// RAR 5 stores it instead of CRC-32 when the archive was made with that option.
struct RARBlake2sp {
    private var leaves = (0..<8).map { RARBlake2s(nodeOffset: $0, nodeDepth: 0, lastNode: $0 == 7) }
    /// Position inside the current 64-byte block, and which leaf it belongs to.
    private var offset = 0
    private var leaf = 0

    mutating func update(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
        var p = bytes
        var left = count
        while left > 0 {
            let take = min(left, 64 - offset)
            leaves[leaf].update(p, take)
            offset += take
            p += take
            left -= take
            if offset == 64 {
                offset = 0
                leaf = (leaf + 1) & 7
            }
        }
    }

    mutating func finish() -> [UInt8] {
        var root = RARBlake2s(nodeOffset: 0, nodeDepth: 1, lastNode: true)
        for i in 0..<8 {
            let digest = leaves[i].finish()
            digest.withUnsafeBufferPointer { root.update($0.baseAddress!, 32) }
        }
        return root.finish()
    }
}
