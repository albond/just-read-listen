import Foundation

// Branch-call-jump (BCJ) filters and the delta filter, written from the public LZMA SDK and XZ Utils descriptions.

enum BranchFilterKind: Sendable {
    case x86, powerPC, arm, armThumb, arm64, sparc
}

/// The x86 filter carries state across buffers.
struct BranchFilterState {
    var x86PreviousMask: UInt32 = 0
    var x86PreviousPosition: UInt32 = 0 &- 5
}

enum BranchFilter {
    /// Converts in place and returns how many leading bytes are final; the rest
    /// need more lookahead and must be passed again with the next buffer.
    static func convert(_ kind: BranchFilterKind, _ buffer: UnsafeMutablePointer<UInt8>, _ size: Int,
                        position: UInt32, encoding: Bool, state: inout BranchFilterState) -> Int {
        switch kind {
        case .x86: x86(buffer, size, position, encoding, &state)
        case .powerPC: powerPC(buffer, size, position, encoding)
        case .arm: arm(buffer, size, position, encoding)
        case .armThumb: armThumb(buffer, size, position, encoding)
        case .arm64: arm64(buffer, size, position, encoding)
        case .sparc: sparc(buffer, size, position, encoding)
        }
    }

    private static func x86(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool,
                            _ state: inout BranchFilterState) -> Int {
        let allowed: [Bool] = [true, true, true, false, true, false, false, false]
        let bitNumber: [UInt32] = [0, 1, 2, 2, 3, 3, 3, 3]
        func isMSByte(_ v: UInt8) -> Bool { v == 0 || v == 0xFF }
        guard size >= 5 else { return 0 }
        var mask = state.x86PreviousMask
        var previous = state.x86PreviousPosition
        if now &- previous > 5 { previous = now &- 5 }
        let limit = size - 5
        var i = 0
        while i <= limit {
            var v = b[i]
            if v != 0xE8, v != 0xE9 {
                i += 1
                continue
            }
            let here = now &+ UInt32(truncatingIfNeeded: i)
            let offset = here &- previous
            previous = here
            if offset > 5 {
                mask = 0
            } else {
                for _ in 0..<offset { mask = (mask & 0x77) << 1 }
            }
            v = b[i + 4]
            if isMSByte(v), allowed[Int((mask >> 1) & 7)], (mask >> 1) < 0x10 {
                var src = UInt32(v) << 24 | UInt32(b[i + 3]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 1])
                var dest: UInt32
                while true {
                    dest = encoding ? src &+ (here &+ 5) : src &- (here &+ 5)
                    if mask == 0 { break }
                    let index = bitNumber[Int(mask >> 1)]
                    v = UInt8(truncatingIfNeeded: dest >> (24 - index * 8))
                    if !isMSByte(v) { break }
                    src = dest ^ ((1 << (32 - index * 8)) &- 1)
                }
                b[i + 4] = ~UInt8(truncatingIfNeeded: ((dest >> 24) & 1) &- 1)
                b[i + 3] = UInt8(truncatingIfNeeded: dest >> 16)
                b[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                b[i + 1] = UInt8(truncatingIfNeeded: dest)
                i += 5
                mask = 0
            } else {
                i += 1
                mask |= 1
                if isMSByte(v) { mask |= 0x10 }
            }
        }
        state.x86PreviousMask = mask
        state.x86PreviousPosition = previous
        return i
    }

    private static func powerPC(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            if b[i] >> 2 == 0x12, b[i + 3] & 3 == 1 {
                let src = (UInt32(b[i]) & 3) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | (UInt32(b[i + 3]) & ~3)
                let pc = now &+ UInt32(truncatingIfNeeded: i)
                let dest = encoding ? pc &+ src : src &- pc
                b[i] = 0x48 | UInt8(truncatingIfNeeded: (dest >> 24) & 0x03)
                b[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                b[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                b[i + 3] = (b[i + 3] & 0x03) | UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }

    private static func arm(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            if b[i + 3] == 0xEB {
                let src = (UInt32(b[i + 2]) << 16 | UInt32(b[i + 1]) << 8 | UInt32(b[i])) << 2
                let pc = now &+ UInt32(truncatingIfNeeded: i) &+ 8
                let dest = (encoding ? pc &+ src : src &- pc) >> 2
                b[i + 2] = UInt8(truncatingIfNeeded: dest >> 16)
                b[i + 1] = UInt8(truncatingIfNeeded: dest >> 8)
                b[i] = UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }

    private static func armThumb(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            if b[i + 1] & 0xF8 == 0xF0, b[i + 3] & 0xF8 == 0xF8 {
                let src = ((UInt32(b[i + 1]) & 7) << 19 | UInt32(b[i]) << 11 | (UInt32(b[i + 3]) & 7) << 8 | UInt32(b[i + 2])) << 1
                let pc = now &+ UInt32(truncatingIfNeeded: i) &+ 4
                let dest = (encoding ? pc &+ src : src &- pc) >> 1
                b[i + 1] = 0xF0 | UInt8(truncatingIfNeeded: (dest >> 19) & 7)
                b[i] = UInt8(truncatingIfNeeded: dest >> 11)
                b[i + 3] = 0xF8 | UInt8(truncatingIfNeeded: (dest >> 8) & 7)
                b[i + 2] = UInt8(truncatingIfNeeded: dest)
                i += 2
            }
            i += 2
        }
        return i
    }

    private static func arm64(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            var instruction = UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
            var pc = now &+ UInt32(truncatingIfNeeded: i)
            var changed = false
            if instruction >> 26 == 0x25 {
                // BL
                let src = instruction
                pc >>= 2
                if !encoding { pc = 0 &- pc }
                instruction = 0x9400_0000 | ((src &+ pc) & 0x03FF_FFFF)
                changed = true
            } else if instruction & 0x9F00_0000 == 0x9000_0000 {
                // ADRP
                let src = ((instruction >> 29) & 3) | ((instruction >> 3) & 0x001F_FFFC)
                if (src &+ 0x0002_0000) & 0x001C_0000 == 0 {
                    instruction &= 0x9000_001F
                    pc >>= 12
                    if !encoding { pc = 0 &- pc }
                    let dest = src &+ pc
                    instruction |= (dest & 3) << 29
                    instruction |= (dest & 0x0003_FFFC) << 3
                    instruction |= (0 &- (dest & 0x0002_0000)) & 0x00E0_0000
                    changed = true
                }
            }
            if changed {
                b[i] = UInt8(truncatingIfNeeded: instruction)
                b[i + 1] = UInt8(truncatingIfNeeded: instruction >> 8)
                b[i + 2] = UInt8(truncatingIfNeeded: instruction >> 16)
                b[i + 3] = UInt8(truncatingIfNeeded: instruction >> 24)
            }
            i += 4
        }
        return i
    }

    private static func sparc(_ b: UnsafeMutablePointer<UInt8>, _ size: Int, _ now: UInt32, _ encoding: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            if (b[i] == 0x40 && b[i + 1] & 0xC0 == 0x00) || (b[i] == 0x7F && b[i + 1] & 0xC0 == 0xC0) {
                var src = UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
                src <<= 2
                let pc = now &+ UInt32(truncatingIfNeeded: i)
                var dest = encoding ? pc &+ src : src &- pc
                dest >>= 2
                dest = ((0 &- ((dest >> 22) & 1)) << 22 & 0x3FFF_FFFF) | (dest & 0x003F_FFFF) | 0x4000_0000
                b[i] = UInt8(truncatingIfNeeded: dest >> 24)
                b[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                b[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                b[i + 3] = UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }
}

/// Decodes a BCJ-filtered stream, holding back the few bytes a filter needs to look ahead.
final class BranchFilterStream: SevenZipInStream {
    private let source: SevenZipInStream
    private let kind: BranchFilterKind
    private var state = BranchFilterState()
    private let buffer: UnsafeMutablePointer<UInt8>
    private let capacity = 1 << 16
    /// Bytes [start, ready) are decoded and waiting; [ready, end) still need lookahead.
    private var start = 0
    private var ready = 0
    private var end = 0
    private var position: UInt32
    private var sourceEnded = false

    init(_ source: SevenZipInStream, kind: BranchFilterKind, properties: [UInt8]) throws {
        self.source = source
        self.kind = kind
        if properties.count >= 4 {
            position = UInt32(properties[0]) | UInt32(properties[1]) << 8 | UInt32(properties[2]) << 16 | UInt32(properties[3]) << 24
        } else {
            position = 0
        }
        buffer = .allocate(capacity: capacity)
    }

    deinit { buffer.deallocate() }

    func read(_ out: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        while true {
            if start < ready {
                let n = min(count, ready - start)
                out.update(from: buffer + start, count: n)
                start += n
                return n
            }
            if sourceEnded, ready == end { return 0 }
            // Keep the undecided tail, then top the buffer up.
            let tail = end - ready
            if ready > 0, tail > 0 { buffer.update(from: buffer + ready, count: tail) }
            start = 0
            ready = 0
            end = tail
            while !sourceEnded, end < capacity {
                let n = try source.read(buffer + end, capacity - end)
                if n == 0 { sourceEnded = true } else { end += n }
                if end >= 4096 { break }
            }
            var done = BranchFilter.convert(kind, buffer, end, position: position, encoding: false, state: &state)
            if sourceEnded { done = end }
            position &+= UInt32(truncatingIfNeeded: done)
            ready = done
        }
    }
}

/// The delta filter: each byte is stored as the difference from the byte `distance` back.
final class DeltaFilterStream: SevenZipInStream {
    private let source: SevenZipInStream
    private let distance: Int
    private var history = [UInt8](repeating: 0, count: 256)
    private var index = 0

    init(_ source: SevenZipInStream, properties: [UInt8]) {
        self.source = source
        distance = Int(properties.first ?? 0) + 1
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws -> Int {
        let n = try source.read(buffer, count)
        let distance = distance
        var index = index
        history.withUnsafeMutableBufferPointer { h in
            for i in 0..<n {
                let value = buffer[i] &+ h[(index &- distance) & 0xFF]
                buffer[i] = value
                h[index & 0xFF] = value
                index &+= 1
            }
        }
        self.index = index & 0xFF
        return n
    }

    /// The encoder, for tests.
    static func encode(_ bytes: inout [UInt8], distance: Int) {
        var previous = [UInt8](repeating: 0, count: 256)
        for i in bytes.indices {
            let original = bytes[i]
            bytes[i] = original &- previous[(i - distance) & 0xFF]
            previous[i & 0xFF] = original
        }
    }
}
