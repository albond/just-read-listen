import Foundation

/// The PPMd model's fixed tables.
final class RARPPMTables: @unchecked Sendable {
    let freeList = RARPPMTables.make(Int.self, 38)
    let indx2Units = RARPPMTables.make(Int.self, 38)
    let units2Indx = RARPPMTables.make(Int.self, 128)
    let ns2Indx = RARPPMTables.make(Int.self, 256)
    let ns2bsIndx = RARPPMTables.make(Int.self, 256)
    let hb2Flag = RARPPMTables.make(Int.self, 256)
    let seeSumm = RARPPMTables.make(UInt16.self, 25 * 16 + 1)
    let seeShift = RARPPMTables.make(UInt8.self, 25 * 16 + 1)
    let seeCount = RARPPMTables.make(UInt8.self, 25 * 16 + 1)
    let binSumm = RARPPMTables.make(UInt16.self, 128 * 64)
    let charMask = RARPPMTables.make(UInt8.self, 256)
    let stateStack = RARPPMTables.make(Int.self, 256)
    let successorStack = RARPPMTables.make(Int.self, 64)

    private static func make<T: FixedWidthInteger>(_: T.Type, _ count: Int) -> UnsafeMutablePointer<T> {
        let p = UnsafeMutablePointer<T>.allocate(capacity: count)
        p.initialize(repeating: 0, count: count)
        return p
    }

    deinit {
        freeList.deallocate(); indx2Units.deallocate(); units2Indx.deallocate()
        ns2Indx.deallocate(); ns2bsIndx.deallocate(); hb2Flag.deallocate()
        seeSumm.deallocate(); seeShift.deallocate(); seeCount.deallocate()
        binSumm.deallocate(); charMask.deallocate(); stateStack.deallocate(); successorStack.deallocate()
    }
}

/// Owns the PPMd model memory.
final class RARPPMHeap: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let byteCount: Int

    init(byteCount: Int) throws {
        guard let raw = calloc(byteCount, 1) else { throw RARError.unsupported("not enough memory for the PPMd model") }
        base = raw
        self.byteCount = byteCount
    }

    deinit { free(base) }
}

/// PPMd variant H, the context-modelling coder RAR 2.9 uses for text-like data,
/// with RAR's carry-less range decoder.
struct RARPPMModel {
    private static let unitSize = 12
    private static let maxFreq = 124
    private static let intervalBits = 7
    private static let periodBits = 7
    private static let binScale = 1 << 14
    private static let top: UInt32 = 1 << 24
    private static let bottom: UInt32 = 1 << 15
    private static let indexCount = 38
    private static let maxOrderLimit = 64
    private static let expEscape: [UInt8] = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]
    private static let initBinEsc: [Int] = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
    private static let dummySee = 25 * 16

    private var heapOwner: RARPPMHeap?
    private var heap = UnsafeMutableRawPointer(bitPattern: 0x10)!
    private var heapStart = 0
    private var heapEnd = 0
    private var subAllocatorSize = 0

    private var text = 0
    private var unitsStart = 0
    private var loUnit = 0
    private var hiUnit = 0
    private var glueCount = 0
    // Fixed-size tables live in raw memory: no bounds or uniqueness checks in the hot loops.
    private let tables = RARPPMTables()
    private var freeList: UnsafeMutablePointer<Int> { tables.freeList }
    private var indx2Units: UnsafeMutablePointer<Int> { tables.indx2Units }
    private var units2Indx: UnsafeMutablePointer<Int> { tables.units2Indx }
    private var ns2Indx: UnsafeMutablePointer<Int> { tables.ns2Indx }
    private var ns2bsIndx: UnsafeMutablePointer<Int> { tables.ns2bsIndx }
    private var hb2Flag: UnsafeMutablePointer<Int> { tables.hb2Flag }
    private var seeSumm: UnsafeMutablePointer<UInt16> { tables.seeSumm }
    private var seeShift: UnsafeMutablePointer<UInt8> { tables.seeShift }
    private var seeCount: UnsafeMutablePointer<UInt8> { tables.seeCount }
    private var binSumm: UnsafeMutablePointer<UInt16> { tables.binSumm }
    private var charMask: UnsafeMutablePointer<UInt8> { tables.charMask }
    private var stateStack: UnsafeMutablePointer<Int> { tables.stateStack }
    private var successorStack: UnsafeMutablePointer<Int> { tables.successorStack }
    private var escCount: UInt8 = 0

    private var minContext = 0
    private var maxContext = 0
    private var foundState = 0
    private var orderFall = 0
    private var initEsc = 0
    private var prevSuccess = 0
    private var maxOrder = 0
    private var hiBitsFlag = 0
    private var runLength = 0
    private var initRL = 0
    private var numMasked = 0

    private var low: UInt32 = 0
    private var code: UInt32 = 0
    private var range: UInt32 = 0
    private var lowCount: UInt32 = 0
    private var highCount: UInt32 = 0
    private var scale: UInt32 = 0

    var isReady: Bool { heapOwner != nil && minContext != 0 }

    init() {
        var k = 0
        for i in 0..<Self.indexCount {
            var step = i >= 12 ? 4 : (i >> 2) + 1
            while step > 0 { units2Indx[k] = i; k += 1; step -= 1 }
            indx2Units[i] = k
        }
        ns2bsIndx[0] = 0
        ns2bsIndx[1] = 2
        for i in 2..<11 { ns2bsIndx[i] = 4 }
        for i in 11..<256 { ns2bsIndx[i] = 6 }
        for i in 0..<3 { ns2Indx[i] = i }
        var m = 3, step = 1, left = 1
        for i in 3..<256 {
            ns2Indx[i] = m
            left -= 1
            if left == 0 { step += 1; left = step; m += 1 }
        }
        for i in 0x40..<0x100 { hb2Flag[i] = 0x08 }
        seeShift[Self.dummySee] = UInt8(Self.periodBits)
    }

    // MARK: Heap access

    @inline(__always) private func u8(_ o: Int) -> Int { Int(heap.load(fromByteOffset: o, as: UInt8.self)) }
    @inline(__always) private func setU8(_ o: Int, _ v: Int) { heap.storeBytes(of: UInt8(truncatingIfNeeded: v), toByteOffset: o, as: UInt8.self) }
    @inline(__always) private func u16(_ o: Int) -> Int { Int(heap.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
    @inline(__always) private func setU16(_ o: Int, _ v: Int) { heap.storeBytes(of: UInt16(truncatingIfNeeded: v), toByteOffset: o, as: UInt16.self) }
    @inline(__always) private func u32(_ o: Int) -> Int { Int(heap.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
    @inline(__always) private func setU32(_ o: Int, _ v: Int) { heap.storeBytes(of: UInt32(truncatingIfNeeded: v), toByteOffset: o, as: UInt32.self) }

    // Context fields.
    @inline(__always) private func numStats(_ c: Int) -> Int { u16(c) }
    @inline(__always) private func setNumStats(_ c: Int, _ v: Int) { setU16(c, v) }
    @inline(__always) private func summFreq(_ c: Int) -> Int { u16(c + 2) }
    @inline(__always) private func setSummFreq(_ c: Int, _ v: Int) { setU16(c + 2, v) }
    @inline(__always) private func stats(_ c: Int) -> Int { u32(c + 4) }
    @inline(__always) private func setStats(_ c: Int, _ v: Int) { setU32(c + 4, v) }
    @inline(__always) private func suffix(_ c: Int) -> Int { u32(c + 8) }
    @inline(__always) private func setSuffix(_ c: Int, _ v: Int) { setU32(c + 8, v) }

    // State fields.
    @inline(__always) private func symbol(_ s: Int) -> Int { u8(s) }
    @inline(__always) private func freq(_ s: Int) -> Int { u8(s + 1) }
    @inline(__always) private func setFreq(_ s: Int, _ v: Int) { setU8(s + 1, v) }
    @inline(__always) private func successor(_ s: Int) -> Int { u32(s + 2) }
    @inline(__always) private func setSuccessor(_ s: Int, _ v: Int) { setU32(s + 2, v) }

    @inline(__always) private func copyState(to dst: Int, from src: Int) {
        (heap + dst).copyMemory(from: heap + src, byteCount: 6)
    }

    @inline(__always) private func swapStates(_ a: Int, _ b: Int) {
        let x = heap.loadUnaligned(fromByteOffset: a, as: UInt32.self)
        let y = heap.loadUnaligned(fromByteOffset: a + 4, as: UInt16.self)
        (heap + a).copyMemory(from: heap + b, byteCount: 6)
        heap.storeBytes(of: x, toByteOffset: b, as: UInt32.self)
        heap.storeBytes(of: y, toByteOffset: b + 4, as: UInt16.self)
    }

    @inline(__always) private func isValidContext(_ c: Int) -> Bool { c > text && c < heapEnd }

    // MARK: Sub-allocator

    @inline(__always) private func u2b(_ units: Int) -> Int { units * Self.unitSize }
    @inline(__always) private func u2i(_ units: Int) -> Int { units2Indx[units - 1] }

    private mutating func startSubAllocator(megabytes: Int) throws {
        let size = megabytes << 20
        if heapOwner == nil || subAllocatorSize != size {
            heapOwner = nil
            // One unit before the area keeps offset 0 free as "null"; one after is the glue sentinel.
            let owner = try RARPPMHeap(byteCount: size + Self.unitSize * 4)
            heapOwner = owner
            heap = owner.base
            subAllocatorSize = size
        }
        heapStart = Self.unitSize
        heapEnd = heapStart + size
    }

    @inline(__always) private mutating func insertNode(_ p: Int, _ index: Int) {
        setU32(p, freeList[index])
        freeList[index] = p
    }

    @inline(__always) private mutating func removeNode(_ index: Int) -> Int {
        let node = freeList[index]
        freeList[index] = u32(node)
        return node
    }

    private mutating func splitBlock(_ pointer: Int, _ oldIndex: Int, _ newIndex: Int) {
        var diff = indx2Units[oldIndex] - indx2Units[newIndex]
        var p = pointer + u2b(indx2Units[newIndex])
        var i = u2i(diff)
        if indx2Units[i] != diff {
            i -= 1
            insertNode(p, i)
            p += u2b(indx2Units[i])
            diff -= indx2Units[i]
        }
        insertNode(p, u2i(diff))
    }

    // Free-block nodes: stamp u16, units u16, next u32, prev u32.
    @inline(__always) private func nodeNext(_ n: Int) -> Int { u32(n + 4) }
    @inline(__always) private func setNodeNext(_ n: Int, _ v: Int) { setU32(n + 4, v) }
    @inline(__always) private func nodePrev(_ n: Int) -> Int { u32(n + 8) }
    @inline(__always) private func setNodePrev(_ n: Int, _ v: Int) { setU32(n + 8, v) }

    private mutating func glueFreeBlocks() {
        let head = heapEnd
        var n = head
        glueCount = 255
        // Every free block joins one list, newest first, stamped 0 with its size.
        for i in 0..<Self.indexCount {
            let units = indx2Units[i]
            var next = freeList[i]
            freeList[i] = 0
            while next != 0 {
                let node = next
                setNodeNext(node, n)
                setNodePrev(n, node)
                n = node
                next = u32(node)
                setU16(node, 0)
                setU16(node + 2, units)
            }
        }
        setU16(head, 1)
        setNodeNext(head, n)
        setNodePrev(n, head)
        if loUnit != hiUnit { setU16(loUnit, 1) }

        // Merge each block with free blocks that follow it in memory.
        while n != head {
            var units = u16(n + 2)
            while true {
                let node2 = n + units * Self.unitSize
                units += u16(node2 + 2)
                if u16(node2) != 0 || units >= 0x10000 { break }
                setNodeNext(nodePrev(node2), nodeNext(node2))
                setNodePrev(nodeNext(node2), nodePrev(node2))
                setU16(n + 2, units)
            }
            n = nodeNext(n)
        }

        // Return the merged blocks to the free lists.
        n = nodeNext(head)
        while n != head {
            var node = n
            let next = nodeNext(node)
            var units = u16(node + 2)
            while units > 128 {
                insertNode(node, Self.indexCount - 1)
                units -= 128
                node += 128 * Self.unitSize
            }
            var i = u2i(units)
            if indx2Units[i] != units {
                i -= 1
                let k = indx2Units[i]
                insertNode(node + k * Self.unitSize, units - k - 1)
            }
            insertNode(node, i)
            n = next
        }
    }

    private mutating func allocUnitsRare(_ index: Int) -> Int {
        if glueCount == 0 {
            glueFreeBlocks()
            if freeList[index] != 0 { return removeNode(index) }
        }
        var i = index
        repeat {
            i += 1
            if i == Self.indexCount {
                glueCount -= 1
                let bytes = u2b(indx2Units[index])
                if unitsStart - text > bytes {
                    unitsStart -= bytes
                    return unitsStart
                }
                return 0
            }
        } while freeList[i] == 0
        let block = removeNode(i)
        splitBlock(block, i, index)
        return block
    }

    private mutating func allocUnits(_ index: Int) -> Int {
        if freeList[index] != 0 { return removeNode(index) }
        let bytes = u2b(indx2Units[index])
        if bytes <= hiUnit - loUnit {
            let block = loUnit
            loUnit += bytes
            return block
        }
        return allocUnitsRare(index)
    }

    private mutating func allocContext() -> Int {
        if hiUnit != loUnit {
            hiUnit -= Self.unitSize
            return hiUnit
        }
        if freeList[0] != 0 { return removeNode(0) }
        return allocUnitsRare(0)
    }

    private mutating func expandUnits(_ old: Int, _ oldUnits: Int) -> Int {
        let i0 = u2i(oldUnits), i1 = u2i(oldUnits + 1)
        if i0 == i1 { return old }
        let block = allocUnits(i1)
        if block != 0 {
            (heap + block).copyMemory(from: heap + old, byteCount: u2b(oldUnits))
            insertNode(old, i0)
        }
        return block
    }

    private mutating func shrinkUnits(_ old: Int, _ oldUnits: Int, _ newUnits: Int) -> Int {
        let i0 = u2i(oldUnits), i1 = u2i(newUnits)
        if i0 == i1 { return old }
        if freeList[i1] != 0 {
            let block = removeNode(i1)
            (heap + block).copyMemory(from: heap + old, byteCount: u2b(newUnits))
            insertNode(old, i0)
            return block
        }
        splitBlock(old, i0, i1)
        return old
    }

    // MARK: Model

    private mutating func restartModel() {
        for i in 0..<256 { charMask[i] = 0 }
        escCount = 1
        for i in 0..<Self.indexCount { freeList[i] = 0 }
        text = heapStart
        hiUnit = text + subAllocatorSize
        loUnit = hiUnit - subAllocatorSize / 8 / Self.unitSize * 7 * Self.unitSize
        unitsStart = loUnit
        glueCount = 0

        orderFall = maxOrder
        initRL = -(maxOrder < 12 ? maxOrder : 12) - 1
        runLength = initRL
        prevSuccess = 0

        hiUnit -= Self.unitSize
        minContext = hiUnit
        maxContext = hiUnit
        setSuffix(minContext, 0)
        setNumStats(minContext, 256)
        setSummFreq(minContext, 257)
        foundState = loUnit
        setStats(minContext, loUnit)
        loUnit += u2b(256 / 2)
        for i in 0..<256 {
            let s = foundState + i * 6
            setU8(s, i)
            setU8(s + 1, 1)
            setSuccessor(s, 0)
        }
        for i in 0..<128 {
            for k in 0..<8 {
                let value = UInt16(Self.binScale - Self.initBinEsc[k] / (i + 2))
                var m = 0
                while m < 64 { binSumm[i * 64 + k + m] = value; m += 8 }
            }
        }
        for i in 0..<25 {
            for k in 0..<16 {
                let idx = i * 16 + k
                seeShift[idx] = UInt8(Self.periodBits - 4)
                seeSumm[idx] = UInt16((5 * i + 10) << (Self.periodBits - 4))
                seeCount[idx] = 4
            }
        }
    }

    private mutating func clearMask() {
        escCount = 1
        for i in 0..<256 { charMask[i] = 0 }
    }

    private mutating func createSuccessors(skip: Bool, _ p1: Int) -> Int {
        var pc = minContext
        let upBranch = successor(foundState)
        let fsSymbol = symbol(foundState)
        var count = 0
        var p = 0
        var useP1 = p1 != 0
        var walk = true
        if !skip {
            successorStack[count] = foundState
            count += 1
            if suffix(pc) == 0 { walk = false }
        }
        if walk {
            repeat {
                if useP1 {
                    p = p1
                    pc = suffix(pc)
                    useP1 = false
                } else {
                    pc = suffix(pc)
                    if numStats(pc) != 1 {
                        p = stats(pc)
                        if symbol(p) != fsSymbol {
                            repeat { p += 6 } while symbol(p) != fsSymbol
                        }
                    } else {
                        p = pc + 2
                    }
                }
                if successor(p) != upBranch {
                    pc = successor(p)
                    break
                }
                if count >= Self.maxOrderLimit { return 0 }
                successorStack[count] = p
                count += 1
            } while suffix(pc) != 0
        }
        if count == 0 { return pc }

        let upSymbol = u8(upBranch)
        let upSuccessor = upBranch + 1
        var upFreq: Int
        if numStats(pc) != 1 {
            if pc <= text { return 0 }
            p = stats(pc)
            if symbol(p) != upSymbol {
                repeat { p += 6 } while symbol(p) != upSymbol
            }
            let cf = freq(p) - 1
            let s0 = summFreq(pc) - numStats(pc) - cf
            if 2 * cf <= s0 {
                upFreq = 1 + (5 * cf > s0 ? 1 : 0)
            } else {
                upFreq = 1 + (2 * cf + 3 * s0 - 1) / max(1, 2 * s0)
            }
        } else {
            upFreq = freq(pc + 2)
        }
        repeat {
            count -= 1
            let c = allocContext()
            if c == 0 { return 0 }
            setNumStats(c, 1)
            setU8(c + 2, upSymbol)
            setU8(c + 3, upFreq)
            setSuccessor(c + 2, upSuccessor)
            setSuffix(c, pc)
            setSuccessor(successorStack[count], c)
            pc = c
        } while count != 0
        return pc
    }

    private mutating func updateModel() {
        let fsSymbol = symbol(foundState)
        let fsFreq = freq(foundState)
        var fsSuccessor = successor(foundState)
        var p = 0
        let mc = minContext
        let pcSuffix = suffix(mc)
        if fsFreq < Self.maxFreq / 4 && pcSuffix != 0 {
            let pc = pcSuffix
            if numStats(pc) != 1 {
                p = stats(pc)
                if symbol(p) != fsSymbol {
                    repeat { p += 6 } while symbol(p) != fsSymbol
                    if freq(p) >= freq(p - 6) {
                        swapStates(p, p - 6)
                        p -= 6
                    }
                }
                if freq(p) < Self.maxFreq - 9 {
                    setFreq(p, freq(p) + 2)
                    setSummFreq(pc, summFreq(pc) + 2)
                }
            } else {
                p = pc + 2
                if freq(p) < 32 { setFreq(p, freq(p) + 1) }
            }
        }
        if orderFall == 0 {
            let created = createSuccessors(skip: true, p)
            setSuccessor(foundState, created)
            minContext = created
            maxContext = created
            if created == 0 { restartModel() }
            return
        }
        setU8(text, fsSymbol)
        text += 1
        var successorRef = text
        if text >= unitsStart { restartModel(); return }
        if fsSuccessor != 0 {
            if fsSuccessor <= text {
                let created = createSuccessors(skip: false, p)
                if created == 0 { restartModel(); return }
                fsSuccessor = created
            }
            orderFall -= 1
            if orderFall == 0 {
                successorRef = fsSuccessor
                if maxContext != minContext { text -= 1 }
            }
        } else {
            setSuccessor(foundState, successorRef)
            fsSuccessor = minContext
        }

        let ns = numStats(mc)
        let s0 = summFreq(mc) - ns - (fsFreq - 1)
        var pc = maxContext
        while pc != mc {
            var ns1 = numStats(pc)
            if ns1 != 1 {
                if ns1 & 1 == 0 {
                    let block = expandUnits(stats(pc), ns1 >> 1)
                    if block == 0 { restartModel(); return }
                    setStats(pc, block)
                }
                let sf = summFreq(pc)
                let add = (2 * ns1 < ns ? 1 : 0) + 2 * ((4 * ns1 <= ns ? 1 : 0) & (sf <= 8 * ns1 ? 1 : 0))
                setSummFreq(pc, sf + add)
            } else {
                let block = allocUnits(0)
                if block == 0 { restartModel(); return }
                copyState(to: block, from: pc + 2)
                setStats(pc, block)
                var f = freq(block)
                if f < Self.maxFreq / 4 - 1 { f += f } else { f = Self.maxFreq - 4 }
                setFreq(block, f)
                setSummFreq(pc, f + initEsc + (ns > 3 ? 1 : 0))
            }
            var cf = 2 * fsFreq * (summFreq(pc) + 6)
            let sf = s0 + summFreq(pc)
            if cf < 6 * sf {
                cf = 1 + (cf > sf ? 1 : 0) + (cf >= 4 * sf ? 1 : 0)
                setSummFreq(pc, summFreq(pc) + 3)
            } else {
                cf = 4 + (cf >= 9 * sf ? 1 : 0) + (cf >= 12 * sf ? 1 : 0) + (cf >= 15 * sf ? 1 : 0)
                setSummFreq(pc, summFreq(pc) + cf)
            }
            let s = stats(pc) + ns1 * 6
            setSuccessor(s, successorRef)
            setU8(s, fsSymbol)
            setFreq(s, cf)
            ns1 += 1
            setNumStats(pc, ns1)
            pc = suffix(pc)
        }
        maxContext = fsSuccessor
        minContext = fsSuccessor
    }

    private mutating func rescale() {
        let mc = minContext
        let oldNS = numStats(mc)
        let st = stats(mc)
        var p = foundState
        while p != st {
            swapStates(p, p - 6)
            p -= 6
        }
        setFreq(st, freq(st) + 4)
        setSummFreq(mc, summFreq(mc) + 4)
        var escFreq = summFreq(mc) - freq(st)
        let adder = orderFall != 0 ? 1 : 0
        setFreq(st, (freq(st) + adder) >> 1)
        var sum = freq(st)
        var i = oldNS - 1
        p = st
        while i > 0 {
            p += 6
            escFreq -= freq(p)
            let f = (freq(p) + adder) >> 1
            setFreq(p, f)
            sum += f
            if f > freq(p - 6) {
                let w = heap.loadUnaligned(fromByteOffset: p, as: UInt32.self)
                let h = heap.loadUnaligned(fromByteOffset: p + 4, as: UInt16.self)
                var p1 = p
                repeat {
                    copyState(to: p1, from: p1 - 6)
                    p1 -= 6
                } while p1 != st && f > freq(p1 - 6)
                heap.storeBytes(of: w, toByteOffset: p1, as: UInt32.self)
                heap.storeBytes(of: h, toByteOffset: p1 + 4, as: UInt16.self)
            }
            i -= 1
        }
        setSummFreq(mc, sum)
        if freq(p) == 0 {
            var zeros = 0
            repeat {
                zeros += 1
                p -= 6
            } while freq(p) == 0
            escFreq += zeros
            let ns = oldNS - zeros
            setNumStats(mc, ns)
            if ns == 1 {
                let w = heap.loadUnaligned(fromByteOffset: st, as: UInt32.self)
                let h = heap.loadUnaligned(fromByteOffset: st + 4, as: UInt16.self)
                var f = Int(w >> 8 & 0xFF)
                repeat {
                    f -= f >> 1
                    escFreq >>= 1
                } while escFreq > 1
                insertNode(st, u2i((oldNS + 1) >> 1))
                let one = mc + 2
                heap.storeBytes(of: w, toByteOffset: one, as: UInt32.self)
                heap.storeBytes(of: h, toByteOffset: one + 4, as: UInt16.self)
                setFreq(one, f)
                foundState = one
                return
            }
        }
        escFreq -= escFreq >> 1
        setSummFreq(mc, summFreq(mc) + escFreq)
        let n0 = (oldNS + 1) >> 1, n1 = (numStats(mc) + 1) >> 1
        if n0 != n1 { setStats(mc, shrinkUnits(st, n0, n1)) }
        foundState = stats(mc)
    }

    // MARK: Range decoder

    @inline(__always) private mutating func rangeCount() -> UInt32 {
        if scale == 0 { return UInt32.max }
        range /= scale
        if range == 0 { return UInt32.max }
        return (code &- low) / range
    }

    @inline(__always) private mutating func rangeShiftCount(_ shift: UInt32) -> UInt32 {
        range >>= shift
        if range == 0 { return UInt32.max }
        return (code &- low) / range
    }

    @inline(__always) private mutating func rangeDecode() {
        low &+= range &* lowCount
        range &*= highCount &- lowCount
    }

    @inline(__always) private mutating func normalize(_ r: inout RARBitReader) {
        while true {
            if (low ^ (low &+ range)) >= Self.top {
                if range >= Self.bottom { break }
                range = (0 &- low) & (Self.bottom - 1)
            }
            code = code << 8 | r.bits(8)
            range <<= 8
            low <<= 8
        }
    }

    // MARK: Symbol decoding

    private mutating func decodeSymbol1() -> Bool {
        let mc = minContext
        scale = UInt32(summFreq(mc))
        var p = stats(mc)
        let count = Int(rangeCount())
        if count >= Int(scale) { return false }
        var hiCnt = freq(p)
        if count < hiCnt {
            highCount = UInt32(hiCnt)
            prevSuccess = 2 * hiCnt > Int(scale) ? 1 : 0
            runLength += prevSuccess
            foundState = p
            hiCnt += 4
            setFreq(p, hiCnt)
            setSummFreq(mc, summFreq(mc) + 4)
            if hiCnt > Self.maxFreq { rescale() }
            lowCount = 0
            return true
        }
        if foundState == 0 { return false }
        prevSuccess = 0
        var i = numStats(mc) - 1
        while true {
            p += 6
            hiCnt += freq(p)
            if hiCnt > count { break }
            i -= 1
            if i == 0 {
                hiBitsFlag = hb2Flag[symbol(foundState)]
                lowCount = UInt32(hiCnt)
                charMask[symbol(p)] = escCount
                numMasked = numStats(mc)
                var k = numMasked - 1
                foundState = 0
                while k > 0 {
                    p -= 6
                    charMask[symbol(p)] = escCount
                    k -= 1
                }
                highCount = scale
                return true
            }
        }
        lowCount = UInt32(hiCnt - freq(p))
        highCount = UInt32(hiCnt)
        // update1
        foundState = p
        setFreq(p, freq(p) + 4)
        setSummFreq(mc, summFreq(mc) + 4)
        if freq(p) > freq(p - 6) {
            swapStates(p, p - 6)
            foundState = p - 6
            if freq(p - 6) > Self.maxFreq { rescale() }
        }
        return true
    }

    private mutating func decodeBinSymbol() {
        let mc = minContext
        let rs = mc + 2
        hiBitsFlag = hb2Flag[symbol(foundState)]
        let rsFreq = freq(rs)
        let index = (min(rsFreq, 128) - 1) * 64
            + prevSuccess + ns2bsIndx[(numStats(suffix(mc)) - 1) & 0xFF]
            + hiBitsFlag + 2 * hb2Flag[symbol(rs)] + ((runLength >> 26) & 0x20)
        var bs = Int(binSumm[index])
        if Int(rangeShiftCount(14)) < bs {
            foundState = rs
            setFreq(rs, rsFreq + (rsFreq < 128 ? 1 : 0))
            lowCount = 0
            highCount = UInt32(bs)
            bs = (bs + (1 << Self.intervalBits) - ((bs + 32) >> 7)) & 0xFFFF
            prevSuccess = 1
            runLength += 1
        } else {
            lowCount = UInt32(bs)
            bs = (bs - ((bs + 32) >> 7)) & 0xFFFF
            highCount = UInt32(Self.binScale)
            initEsc = Int(Self.expEscape[bs >> 10])
            numMasked = 1
            charMask[symbol(rs)] = escCount
            prevSuccess = 0
            foundState = 0
        }
        binSumm[index] = UInt16(bs)
    }

    private mutating func decodeSymbol2() -> Bool {
        let mc = minContext
        let ns = numStats(mc)
        var i = ns - numMasked
        guard i > 0 else { return false }
        // Pick the secondary escape estimator.
        var see = Self.dummySee
        if ns != 256 {
            see = ns2Indx[(i - 1) & 0xFF] * 16
                + (i < numStats(suffix(mc)) - ns ? 1 : 0)
                + 2 * (summFreq(mc) < 11 * ns ? 1 : 0)
                + 4 * (numMasked > i ? 1 : 0)
                + hiBitsFlag
            let mean = UInt32(seeSumm[see]) >> UInt32(seeShift[see])
            seeSumm[see] = seeSumm[see] &- UInt16(truncatingIfNeeded: mean)
            scale = mean + (mean == 0 ? 1 : 0)
        } else {
            scale = 1
        }
        var p = stats(mc) - 6
        var hiCnt = 0
        var n = 0
        let limit = stats(mc) + ns * 6
        repeat {
            repeat { p += 6 } while p < limit && charMask[symbol(p)] == escCount
            if p >= limit || n >= 256 { return false }
            hiCnt += freq(p)
            stateStack[n] = p
            n += 1
            i -= 1
        } while i != 0
        scale &+= UInt32(hiCnt)
        let count = Int(rangeCount())
        if count >= Int(scale) { return false }
        if count < hiCnt {
            hiCnt = 0
            var k = 0
            p = stateStack[0]
            while true {
                hiCnt += freq(p)
                if hiCnt > count { break }
                k += 1
                if k >= n { return false }
                p = stateStack[k]
            }
            lowCount = UInt32(hiCnt - freq(p))
            highCount = UInt32(hiCnt)
            if see != Self.dummySee, seeShift[see] < UInt8(Self.periodBits) {
                seeCount[see] &-= 1
                if seeCount[see] == 0 {
                    seeSumm[see] = seeSumm[see] &+ seeSumm[see]
                    seeCount[see] = UInt8(truncatingIfNeeded: 3 << Int(seeShift[see]))
                    seeShift[see] += 1
                }
            }
            // update2
            foundState = p
            setFreq(p, freq(p) + 4)
            setSummFreq(mc, summFreq(mc) + 4)
            if freq(p) > Self.maxFreq { rescale() }
            escCount &+= 1
            runLength = initRL
        } else {
            lowCount = UInt32(hiCnt)
            highCount = scale
            for k in 0..<n { charMask[symbol(stateStack[k])] = escCount }
            seeSumm[see] = seeSumm[see] &+ UInt16(truncatingIfNeeded: scale)
            numMasked = ns
        }
        return true
    }

    // MARK: Public entry points

    /// Reads a PPM block header (byte aligned) and starts or resumes the model.
    /// Returns false when the block refers to a model that does not exist.
    mutating func startBlock(_ r: inout RARBitReader, escapeChar: inout Int) throws -> Bool {
        let flags = Int(r.bits(8))
        let reset = flags & 0x20 != 0
        var megabytes = 0
        if reset {
            megabytes = Int(r.bits(8))
        } else if heapOwner == nil || minContext == 0 {
            return false
        }
        if flags & 0x40 != 0 { escapeChar = Int(r.bits(8)) }
        low = 0
        code = 0
        range = 0xFFFF_FFFF
        for _ in 0..<4 { code = code << 8 | r.bits(8) }
        if reset {
            var order = (flags & 0x1F) + 1
            if order > 16 { order = 16 + (order - 16) * 3 }
            if order == 1 {
                heapOwner = nil
                minContext = 0
                return false
            }
            try startSubAllocator(megabytes: megabytes + 1)
            maxOrder = order
            restartModel()
        }
        return minContext != 0
    }

    /// A new stream may not continue the previous stream's model; the memory stays for reuse.
    mutating func forgetModel() {
        minContext = 0
        maxContext = 0
    }

    /// Decodes one byte, or returns -1 for broken data.
    mutating func decodeChar(_ r: inout RARBitReader) -> Int {
        guard heapOwner != nil, isValidContext(minContext) else { return -1 }
        if numStats(minContext) != 1 {
            let s = stats(minContext)
            guard s > text && s < heapEnd else { return -1 }
            guard decodeSymbol1() else { return -1 }
        } else {
            decodeBinSymbol()
        }
        rangeDecode()
        while foundState == 0 {
            normalize(&r)
            repeat {
                orderFall += 1
                minContext = suffix(minContext)
                guard isValidContext(minContext) else { return -1 }
            } while numStats(minContext) == numMasked
            guard decodeSymbol2() else { return -1 }
            rangeDecode()
        }
        let result = symbol(foundState)
        let next = successor(foundState)
        if orderFall == 0 && next > text {
            minContext = next
            maxContext = next
        } else {
            updateModel()
            if escCount == 0 { clearMask() }
        }
        normalize(&r)
        return result
    }
}
