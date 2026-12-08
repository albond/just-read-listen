import Foundation
import Synchronization

/// PalmDOC compression: a byte-oriented LZ77 with 2-byte back references and a short form for a space
/// followed by a letter. Records are at most 4096 bytes when unpacked.
enum PalmDOC {
    static func decompress(_ input: Data) -> Data {
        var output = [UInt8]()
        output.reserveCapacity(max(4096, input.count * 2))
        input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.count
            var index = 0
            while index < end {
                let byte = bytes[index]
                index += 1
                switch byte {
                case 1...8:
                    // So many bytes copied as they are.
                    let length = min(Int(byte), end - index)
                    output.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[index..<(index + length)]))
                    index += length
                case 0x80...0xBF:
                    guard index < end else { return }
                    let pair = Int(byte) << 8 | Int(bytes[index])
                    index += 1
                    let distance = (pair >> 3) & 0x07FF
                    let length = (pair & 7) + 3
                    // A reference before the start of the record is broken: it is skipped.
                    guard distance > 0, distance <= output.count else { continue }
                    let start = output.count - distance
                    if distance >= length {
                        output.append(contentsOf: output[start..<(start + length)])
                    } else {
                        // The copy overlaps what it writes: byte by byte.
                        for offset in 0..<length { output.append(output[start + offset]) }
                    }
                case 0xC0...0xFF:
                    output.append(0x20)
                    output.append(byte ^ 0x80)
                default:
                    output.append(byte)
                }
            }
        }
        return Data(output)
    }
}

/// Huffman coding with a dictionary of phrases (HUFF and CDIC records), used by large Mobipocket books.
/// A phrase may itself be coded; it is unpacked the first time it is needed and kept.
final class HuffCDIC: Sendable {
    private struct Code {
        var length: UInt8
        var terminal: Bool
        var maxCode: UInt32
    }

    private struct Phrase {
        var bytes: Data
        var unpacked: Bool
    }

    /// The first table, indexed by the top 8 bits of the code.
    private let lookup: [Code]
    /// Smallest and largest left-aligned code of every length from 0 to 32.
    private let minCodes: [UInt64]
    private let maxCodes: [UInt64]
    private let phrases: Mutex<[Phrase]>

    init(huff: Data, dictionaries: [Data]) throws {
        let reader = BigEndian(huff)
        guard reader.starts(with: "HUFF"), let first = reader.index(8), let second = reader.index(12) else {
            throw MOBIError.damaged("the Huffman table is missing")
        }
        var lookup: [Code] = []
        lookup.reserveCapacity(256)
        for entry in 0..<256 {
            guard let value = reader.u32(first + entry * 4) else { throw MOBIError.damaged("the Huffman table is cut short") }
            let length = UInt8(value & 0x1F)
            guard length > 0 else { throw MOBIError.damaged("the Huffman table is wrong") }
            let max = (UInt64(value >> 8) + 1) << (32 - UInt64(length)) &- 1
            lookup.append(Code(length: length, terminal: value & 0x80 != 0, maxCode: UInt32(truncatingIfNeeded: max)))
        }
        var minCodes: [UInt64] = [0]
        var maxCodes: [UInt64] = [UInt64.max]
        for length in 1...32 {
            guard let low = reader.u32(second + (length - 1) * 8), let high = reader.u32(second + (length - 1) * 8 + 4) else {
                throw MOBIError.damaged("the Huffman table is cut short")
            }
            minCodes.append(UInt64(low) << (32 - UInt64(length)))
            maxCodes.append(((UInt64(high) + 1) << (32 - UInt64(length))) &- 1)
        }
        var phrases: [Phrase] = []
        for dictionary in dictionaries {
            let cdic = BigEndian(dictionary)
            guard cdic.starts(with: "CDIC"), let total = cdic.u32(8), let bits = cdic.u32(12), bits < 32 else {
                throw MOBIError.damaged("a phrase dictionary is missing")
            }
            let count = min(1 << Int(bits), Int(total) - phrases.count)
            guard count > 0 else { continue }
            for entry in 0..<count {
                guard let offset = cdic.u16(16 + entry * 2), let header = cdic.u16(16 + Int(offset)) else {
                    throw MOBIError.damaged("a phrase dictionary is cut short")
                }
                let length = Int(header & 0x7FFF)
                let bytes = cdic.bytes(18 + Int(offset), length) ?? Data()
                phrases.append(Phrase(bytes: Data(bytes), unpacked: header & 0x8000 != 0))
            }
        }
        self.lookup = lookup
        self.minCodes = minCodes
        self.maxCodes = maxCodes
        self.phrases = Mutex(phrases)
    }

    static let maxPhraseBytes = 32_768
    static let maxRecordBytes = 1 << 20

    func decompress(_ input: Data) -> Data {
        phrases.withLock { phrases in
            var output = Data()
            output.reserveCapacity(4096)
            unpack(input, into: &output, phrases: &phrases, depth: 0, limit: Self.maxRecordBytes)
            return output
        }
    }

    private func unpack(_ input: Data, into output: inout Data, phrases: inout [Phrase], depth: Int, limit: Int) {
        // A dictionary that refers to itself over and over is broken; it is not followed for ever.
        guard depth < 32, output.count < limit else { return }
        let bytes = [UInt8](input) + [UInt8](repeating: 0, count: 8)
        var bitsLeft = input.count * 8
        var position = 0
        var window = Self.word(bytes, at: 0)
        var available = 32
        while output.count < limit {
            if available <= 0 {
                position += 4
                guard position + 8 <= bytes.count else { return }
                window = Self.word(bytes, at: position)
                available += 32
            }
            let code = UInt64((window >> UInt64(available)) & 0xFFFF_FFFF)
            let entry = lookup[Int(code >> 24)]
            var length = Int(entry.length)
            var maxCode = UInt64(entry.maxCode)
            if !entry.terminal {
                while length < 32, code < minCodes[length] { length += 1 }
                maxCode = maxCodes[length]
            }
            available -= length
            bitsLeft -= length
            guard bitsLeft >= 0 else { return }
            let index = Int(truncatingIfNeeded: (maxCode &- code) >> UInt64(32 - length))
            guard index >= 0, index < phrases.count else { return }
            let chunk: Data
            if phrases[index].unpacked {
                chunk = phrases[index].bytes
            } else {
                let coded = phrases[index].bytes
                // Marked as unpacked first, so a phrase that names itself ends instead of looping.
                phrases[index] = Phrase(bytes: Data(), unpacked: true)
                var plain = Data()
                unpack(coded, into: &plain, phrases: &phrases, depth: depth + 1, limit: Self.maxPhraseBytes)
                phrases[index] = Phrase(bytes: plain, unpacked: true)
                chunk = plain
            }
            let remaining = limit - output.count
            if chunk.count <= remaining {
                output.append(chunk)
            } else {
                output.append(chunk.prefix(remaining))
                return
            }
        }
    }

    private static func word(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in offset..<(offset + 8) { value = value << 8 | UInt64(bytes[index]) }
        return value
    }
}
