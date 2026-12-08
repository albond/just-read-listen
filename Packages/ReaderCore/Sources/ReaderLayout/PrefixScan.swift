import Accelerate
import Foundation

/// The running sums of the line index: absolute tops from stored steps (every table read from disk) and the book's
/// chapter heights added up. Two ways of summing, both exact: a plain loop over integers, and Accelerate (vDSP in
/// doubles, exact while a sum stays below 2⁵³). Which one is used is decided by measurement (`CorpusCheck index`
/// prints both on real books; the numbers are in `pagination-index.md`, Status).
public enum PrefixScan: Sendable, CaseIterable {
    case scalar
    case accelerate

    /// The way the index sums: the faster one on the measured books.
    public static let standard: PrefixScan = .scalar

    /// Tops from steps: `tops[i] = Σ steps[0...i]`, an escaped step (`0xFFFF`) taken from `escapes` (sorted by entry).
    public func tops(steps: [UInt16], escapes: [(entry: Int, value: Int32)]) -> [Int32] {
        switch self {
        case .scalar: Self.scalarTops(steps: steps, escapes: escapes)
        case .accelerate: Self.acceleratedTops(steps: steps, escapes: escapes)
        }
    }

    /// Running sums of whole numbers, the first one included: `out[i] = Σ values[0...i]`.
    public func sums(_ values: [Int]) -> [Int] {
        switch self {
        case .scalar:
            var total = 0
            return values.map { value in
                total += value
                return total
            }
        case .accelerate:
            guard !values.isEmpty else { return [] }
            let doubles = values.map(Double.init)
            var out = [Double](repeating: 0, count: doubles.count)
            var one = 1.0
            vDSP_vrsumD(doubles, 1, &one, &out, 1, vDSP_Length(doubles.count))
            let first = doubles[0]
            return out.map { Int(($0 + first).rounded()) }
        }
    }

    static func scalarTops(steps: [UInt16], escapes: [(entry: Int, value: Int32)]) -> [Int32] {
        let n = steps.count
        return [Int32](unsafeUninitializedCapacity: n) { tops, initialised in
            steps.withUnsafeBufferPointer { steps in
                var top: Int32 = 0, next = 0
                for i in 0..<n {
                    let step = steps[i]
                    if step == LineTable.escapeMark {
                        while next < escapes.count, escapes[next].entry < i { next += 1 }
                        top &+= next < escapes.count && escapes[next].entry == i ? escapes[next].value : 0
                    } else {
                        top &+= Int32(step)
                    }
                    tops[i] = top
                }
            }
            initialised = n
        }
    }

    static func acceleratedTops(steps: [UInt16], escapes: [(entry: Int, value: Int32)]) -> [Int32] {
        let n = steps.count
        guard n > 0 else { return [] }
        var values = [Double](repeating: 0, count: n)
        vDSP_vfltu16D(steps, 1, &values, 1, vDSP_Length(n))
        // An escaped step reads 65535; its real value goes in before summing, and a mark with no escape counts 0.
        if !escapes.isEmpty || steps.contains(LineTable.escapeMark) {
            var next = 0
            for i in 0..<n where steps[i] == LineTable.escapeMark {
                while next < escapes.count, escapes[next].entry < i { next += 1 }
                values[i] = next < escapes.count && escapes[next].entry == i ? Double(escapes[next].value) : 0
            }
        }
        var sums = [Double](repeating: 0, count: n)
        var one = 1.0
        // vDSP's running sum leaves the first value out: out[0] = 0, out[i] = out[i − 1] + values[i].
        vDSP_vrsumD(values, 1, &one, &sums, 1, vDSP_Length(n))
        var first = values[0]
        vDSP_vsaddD(sums, 1, &first, &sums, 1, vDSP_Length(n))
        var tops = [Int32](repeating: 0, count: n)
        vDSP_vfixr32D(sums, 1, &tops, 1, vDSP_Length(n))
        return tops
    }
}
