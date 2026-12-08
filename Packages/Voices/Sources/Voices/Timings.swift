import Foundation

/// Turns the many ways services report timing into words placed in the request's text.
public enum Timings {
    /// From one time per character (ElevenLabs `alignment`): a word is a run of letters, digits and the marks
    /// inside a word; it starts with its first character and ends with its last. `characters` are the service's
    /// characters, which are the text's own characters in order.
    public static func words(text: String, characters: [String], starts: [Double], ends: [Double]) -> [WordTiming] {
        let count = min(characters.count, starts.count, ends.count)
        guard count > 0 else { return [] }
        let source = text as NSString
        var result: [WordTiming] = []
        var location = 0
        var current: (offset: Int, length: Int, start: Double, end: Double)?
        for index in 0..<count {
            let character = characters[index]
            // Find the character in the text from where the last one was, so the place stays in the text's units.
            let found = source.range(of: character, options: [.literal], range: NSRange(location: location, length: source.length - location))
            let isWord = character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
                || (current != nil && (character == "'" || character == "’" || character == "-") && index + 1 < count
                    && characters[index + 1].unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) })
            if found.location == NSNotFound {
                continue
            }
            location = NSMaxRange(found)
            if isWord {
                if var word = current {
                    word.length = NSMaxRange(found) - word.offset
                    word.end = ends[index]
                    current = word
                } else {
                    current = (found.location, found.length, starts[index], ends[index])
                }
            } else if let word = current {
                result.append(WordTiming(offset: word.offset, length: word.length, start: word.start, end: word.end))
                current = nil
            }
        }
        if let word = current { result.append(WordTiming(offset: word.offset, length: word.length, start: word.start, end: word.end)) }
        return result
    }

    /// From words given as strings in order with their times (Polly marks, Azure boundaries, Deepgram, Cartesia,
    /// Inworld, aligners): each word is looked for in the text after the previous one. Words not found are skipped.
    public static func place(words: [(text: String, start: Double, end: Double)], in text: String) -> [WordTiming] {
        let source = text as NSString
        var location = 0
        var result: [WordTiming] = []
        for word in words {
            let wanted = word.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !wanted.isEmpty, location < source.length else { continue }
            let found = source.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: NSRange(location: location, length: source.length - location))
            guard found.location != NSNotFound else { continue }
            result.append(WordTiming(offset: found.location, length: found.length, start: word.start, end: word.end))
            location = NSMaxRange(found)
        }
        return result
    }

    /// A UTF-8 byte offset into the text (Polly speech marks) as a UTF-16 offset.
    public static func utf16Offset(ofUTF8 byteOffset: Int, in text: String) -> Int {
        guard byteOffset > 0 else { return 0 }
        let utf8 = text.utf8
        guard let index = utf8.index(utf8.startIndex, offsetBy: byteOffset, limitedBy: utf8.endIndex) else { return (text as NSString).length }
        // A byte inside a character goes back to where the character starts.
        var aligned = index
        while aligned > utf8.startIndex, aligned.samePosition(in: text.unicodeScalars) == nil {
            aligned = utf8.index(before: aligned)
        }
        return text.utf16.distance(from: text.utf16.startIndex, to: aligned.samePosition(in: text.utf16) ?? text.utf16.endIndex)
    }

    /// Word times guessed from the length of the words, for engines that give none: the clip's time is shared out
    /// in proportion to the characters, so the text still moves on roughly with the voice.
    public static func estimated(text: String, duration: Double) -> [WordTiming] {
        let source = text as NSString
        var words: [NSRange] = []
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            words.append(range)
        }
        let total = words.reduce(0) { $0 + $1.length }
        guard total > 0, duration > 0 else { return [] }
        var time = 0.0
        return words.map { range in
            let span = duration * Double(range.length) / Double(total)
            defer { time += span }
            return WordTiming(offset: range.location, length: range.length, start: time, end: time + span)
        }
    }
}

/// Audio helpers shared by the engines.
public enum Audio {
    /// Parsed RIFF/WAVE header layout, scanning chunks directly without copying sample bytes.
    struct WAVHeader: Sendable {
        var sampleRate: Int
        var channels: Int
        var byteRate: Int
        var dataRange: Range<Int>

        init(sampleRate: Int, channels: Int, byteRate: Int, dataRange: Range<Int>) {
            self.sampleRate = sampleRate
            self.channels = channels
            self.byteRate = byteRate
            self.dataRange = dataRange
        }

        static func isRIFF(_ data: Data) -> Bool {
            guard data.count >= 4 else { return false }
            return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                guard raw.count >= 4 else { return false }
                return raw[0] == 0x52 && raw[1] == 0x49 && raw[2] == 0x46 && raw[3] == 0x46
            }
        }

        /// Byte offset where the `"data"` chunk's samples start, even before the sample payload has arrived.
        static func dataStart(_ data: Data) -> Int? {
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
                guard raw.count >= 12,
                      raw[0] == 0x52, raw[1] == 0x49, raw[2] == 0x46, raw[3] == 0x46,
                      raw[8] == 0x57, raw[9] == 0x41, raw[10] == 0x56, raw[11] == 0x45 else { return nil }
                var position = 12
                while position + 8 <= raw.count {
                    let size = Int(raw.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self).littleEndian)
                    let body = position + 8
                    if raw[position] == 0x64, raw[position + 1] == 0x61, raw[position + 2] == 0x74, raw[position + 3] == 0x61 {
                        return body
                    }
                    let padded = size + (size & 1)
                    guard padded >= 0, body <= raw.count - padded else { return nil }
                    position = body + padded
                }
                return nil
            }
        }

        init?(_ data: Data) {
            let parsed = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> WAVHeader? in
                guard raw.count >= 12,
                      raw[0] == 0x52, raw[1] == 0x49, raw[2] == 0x46, raw[3] == 0x46,
                      raw[8] == 0x57, raw[9] == 0x41, raw[10] == 0x56, raw[11] == 0x45 else { return nil }
                var position = 12
                var fmt: (rate: Int, channels: Int, byteRate: Int)?
                while position + 8 <= raw.count {
                    let size = Int(raw.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self).littleEndian)
                    let body = position + 8
                    if raw[position] == 0x66, raw[position + 1] == 0x6D, raw[position + 2] == 0x74, raw[position + 3] == 0x20,
                       body + 12 <= raw.count {
                        let channels = Int(raw.loadUnaligned(fromByteOffset: body + 2, as: UInt16.self).littleEndian)
                        let rate = Int(raw.loadUnaligned(fromByteOffset: body + 4, as: UInt32.self).littleEndian)
                        let byteRate = Int(raw.loadUnaligned(fromByteOffset: body + 8, as: UInt32.self).littleEndian)
                        fmt = (rate, channels, byteRate)
                    } else if raw[position] == 0x64, raw[position + 1] == 0x61, raw[position + 2] == 0x74, raw[position + 3] == 0x61 {
                        guard let fmt, fmt.rate > 0, fmt.byteRate > 0, fmt.channels > 0 else { return nil }
                        let end = (size == 0 || size > raw.count - body) ? raw.count : body + size
                        return WAVHeader(sampleRate: fmt.rate, channels: fmt.channels, byteRate: fmt.byteRate, dataRange: body..<end)
                    }
                    let padded = size + (size & 1)
                    guard padded >= 0, body <= raw.count - padded else { return nil }
                    position = body + padded
                }
                return nil
            }
            guard let parsed else { return nil }
            self = parsed
        }
    }

    private static func writeWAVHeader(into raw: UnsafeMutableRawBufferPointer, dataByteCount: Int, sampleRate: Int, channels: Int) {
        let byteRate = sampleRate * channels * 2
        raw.storeBytes(of: UInt32(0x4646_4952).littleEndian, toByteOffset: 0, as: UInt32.self) // "RIFF"
        raw.storeBytes(of: UInt32(truncatingIfNeeded: 36 + dataByteCount).littleEndian, toByteOffset: 4, as: UInt32.self)
        raw.storeBytes(of: UInt32(0x4556_4157).littleEndian, toByteOffset: 8, as: UInt32.self) // "WAVE"
        raw.storeBytes(of: UInt32(0x2074_6D66).littleEndian, toByteOffset: 12, as: UInt32.self) // "fmt "
        raw.storeBytes(of: UInt32(16).littleEndian, toByteOffset: 16, as: UInt32.self)
        raw.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 20, as: UInt16.self)
        raw.storeBytes(of: UInt16(truncatingIfNeeded: channels).littleEndian, toByteOffset: 22, as: UInt16.self)
        raw.storeBytes(of: UInt32(truncatingIfNeeded: sampleRate).littleEndian, toByteOffset: 24, as: UInt32.self)
        raw.storeBytes(of: UInt32(truncatingIfNeeded: byteRate).littleEndian, toByteOffset: 28, as: UInt32.self)
        raw.storeBytes(of: UInt16(truncatingIfNeeded: channels * 2).littleEndian, toByteOffset: 32, as: UInt16.self)
        raw.storeBytes(of: UInt16(16).littleEndian, toByteOffset: 34, as: UInt16.self)
        raw.storeBytes(of: UInt32(0x6174_6164).littleEndian, toByteOffset: 36, as: UInt32.self) // "data"
        raw.storeBytes(of: UInt32(truncatingIfNeeded: dataByteCount).littleEndian, toByteOffset: 40, as: UInt32.self)
    }

    /// Raw 16-bit little-endian mono PCM wrapped in a WAV header, so a player can open it.
    public static func wav(pcm16 data: Data, sampleRate: Int, channels: Int = 1) -> Data {
        var out = Data(count: 44 + data.count)
        out.withUnsafeMutableBytes { dst in
            writeWAVHeader(into: dst, dataByteCount: data.count, sampleRate: sampleRate, channels: channels)
            if !data.isEmpty, let dstBase = dst.baseAddress {
                data.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        dstBase.advanced(by: 44).copyMemory(from: srcBase, byteCount: data.count)
                    }
                }
            }
        }
        return out
    }

    /// Float samples from -1 to 1 as a 16-bit WAV, written in a single pass.
    public static func wav(samples: [Float], sampleRate: Int) -> Data {
        let dataByteCount = samples.count * 2
        var out = Data(count: 44 + dataByteCount)
        out.withUnsafeMutableBytes { dst in
            writeWAVHeader(into: dst, dataByteCount: dataByteCount, sampleRate: sampleRate, channels: 1)
            let scale = Float(Int16.max)
            for (index, sample) in samples.enumerated() {
                let clamped = sample.isNaN ? Float(0) : max(-1, min(1, sample))
                let pcm = Int16(clamped * scale).littleEndian
                dst.storeBytes(of: pcm, toByteOffset: 44 + index * 2, as: Int16.self)
            }
        }
        return out
    }

    /// The length of a WAV in seconds, read from its chunks; nil for non-WAV formats or empty/header-only WAV data.
    public static func wavDuration(_ data: Data) -> Double? {
        guard let header = WAVHeader(data), !header.dataRange.isEmpty else { return nil }
        return Double(header.dataRange.count) / Double(header.byteRate)
    }
}

/// Canonical XML/SSML character escaping shared by engines.
enum XMLEscaping {
    static func escape(_ text: String, invalidControlReplacement: String = "") -> String {
        var result = ""
        result.reserveCapacity(text.utf16.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            case "\t", "\n", "\r": result.unicodeScalars.append(scalar)
            default:
                let value = scalar.value
                if value < 0x20 || value == 0xFFFE || value == 0xFFFF {
                    result += invalidControlReplacement
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }
}
