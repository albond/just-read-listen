import CoreFoundation
import Foundation

/// Shared low-level utilities across archive, document, and e-book format readers.
enum FormatSupport {
    /// Maximum unpacked entry size held whole in memory at once.
    static var maxEntryBytes: Int {
        #if os(iOS) || os(visionOS) || os(watchOS) || os(tvOS)
        128 << 20
        #else
        512 << 20
        #endif
    }

    /// DOS Cyrillic (code page 866), used by legacy Windows archivers for non-UTF-8 entry names.
    static let dosCyrillic = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosRussian.rawValue))
    )

    /// Characters Windows-1252 maps to `0x80...0x9F`; all other single bytes match ISO-8859-1.
    static let windows1252High: [UInt16] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    @inline(__always)
    static func windows1252Scalar(_ value: UInt32) -> UInt32 {
        (0x80...0x9F).contains(value) ? UInt32(windows1252High[Int(value - 0x80)]) : value
    }

    static func decodeWindows1252(_ bytes: Data) -> String {
        if !bytes.contains(where: { $0 >= 0x80 }) { return String(decoding: bytes, as: UTF8.self) }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            let code = windows1252Scalar(UInt32(byte))
            if let scalar = Unicode.Scalar(code) { scalars.append(scalar) }
        }
        return String(scalars)
    }

    /// Primary Windows language IDs (`LANG_*`, low 10 bits of an LCID) to BCP 47 language codes.
    private static let primaryLanguages: [UInt32: String] = [
        0x01: "ar", 0x02: "bg", 0x03: "ca", 0x04: "zh", 0x05: "cs", 0x06: "da", 0x07: "de", 0x08: "el",
        0x09: "en", 0x0A: "es", 0x0B: "fi", 0x0C: "fr", 0x0D: "he", 0x0E: "hu", 0x0F: "is", 0x10: "it",
        0x11: "ja", 0x12: "ko", 0x13: "nl", 0x14: "nb", 0x15: "pl", 0x16: "pt", 0x17: "rm", 0x18: "ro",
        0x19: "ru", 0x1A: "hr", 0x1B: "sk", 0x1C: "sq", 0x1D: "sv", 0x1E: "th", 0x1F: "tr", 0x20: "ur",
        0x21: "id", 0x22: "uk", 0x23: "be", 0x24: "sl", 0x25: "et", 0x26: "lv", 0x27: "lt", 0x29: "fa",
        0x2A: "vi", 0x2B: "hy", 0x2C: "az", 0x2D: "eu", 0x2F: "mk", 0x36: "af", 0x37: "ka", 0x39: "hi",
        0x3E: "ms", 0x3F: "kk", 0x40: "ky", 0x41: "sw", 0x43: "uz", 0x44: "tt", 0x49: "ta", 0x4E: "mr",
        0x50: "mn",
    ]

    /// Converts a Windows LCID (or bare primary language ID, as in MOBI headers) to a BCP 47 language code.
    static func windowsLanguage(_ locale: UInt32) -> String? {
        guard locale != 0 else { return nil }
        let low16 = locale & 0xFFFF
        if low16 >= 0x0400, let identifier = Locale.identifier(fromWindowsLocaleCode: Int(low16)),
           let code = Locale(identifier: identifier).language.languageCode?.identifier, !code.isEmpty {
            return code
        }
        let primary = locale & 0x3FF
        if let known = primaryLanguages[primary] { return known }
        if primary != 0, let identifier = Locale.identifier(fromWindowsLocaleCode: Int(primary | 0x0400)),
           let code = Locale(identifier: identifier).language.languageCode?.identifier, !code.isEmpty {
            return code
        }
        return nil
    }

    private static let romanTable: [(Int, String)] = [
        (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"),
        (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"),
    ]

    /// Formats `1..<5000` as uppercase Roman numerals; values outside that range format as decimal.
    static func roman(_ value: Int) -> String {
        guard value > 0, value < 5000 else { return String(value) }
        var rest = value
        var result = ""
        for (amount, numeral) in romanTable {
            while rest >= amount {
                result += numeral
                rest -= amount
            }
        }
        return result
    }

    /// Formats `value >= 1` as repeated letters (`A`...`Z`, `AA`...`ZZ`, capped at 100 repeats).
    static func letters(_ value: Int, upper: Bool = true) -> String {
        guard value > 0 else { return String(value) }
        let base = upper ? 65 : 97
        let letter = Character(Unicode.Scalar(UInt8(base + (value - 1) % 26)))
        return String(repeating: letter, count: min((value - 1) / 26 + 1, 100))
    }

    /// Resolves a relative reference against `folder` inside a package.
    /// When `clamped` is false, external URLs (`://`), empty targets, and `..` climbing past the root return `nil`.
    /// When `clamped` is true, extra `..` at the root are ignored (forgiving EPUB/CHM links).
    static func joinPath(_ folder: String, _ reference: String, clamped: Bool) -> String? {
        var target = reference
        if let hash = target.firstIndex(of: "#") { target = String(target[..<hash]) }
        target = target.removingPercentEncoding ?? target
        if !clamped {
            guard !target.isEmpty, !target.contains("://") else { return nil }
        }
        var parts: [Substring] = (folder.isEmpty || target.hasPrefix("/")) ? [] : folder.split(separator: "/")
        for piece in target.split(separator: "/") {
            switch piece {
            case ".":
                continue
            case "..":
                if parts.isEmpty {
                    if !clamped { return nil }
                } else {
                    parts.removeLast()
                }
            default:
                parts.append(piece)
            }
        }
        if !clamped && parts.isEmpty { return nil }
        return parts.joined(separator: "/")
    }
}

/// IEEE CRC-32 (reflected polynomial `0xEDB88320`, as in ZIP, RAR, and 7z), slicing by eight bytes.
struct CRC32: Sendable {
    private static let tables: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            table[i] = c
        }
        for i in 0..<256 {
            for k in 1..<8 {
                let previous = table[(k - 1) * 256 + i]
                table[k * 256 + i] = (previous >> 8) ^ table[Int(previous & 0xFF)]
            }
        }
        return table
    }()

    private(set) var state: UInt32 = 0xFFFF_FFFF

    var value: UInt32 { state ^ 0xFFFF_FFFF }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        state = ~Self.update(~state, bytes)
    }

    /// Continues a running finished CRC (start from `0`).
    static func update(_ crc: UInt32, _ bytes: UnsafeRawBufferPointer) -> UInt32 {
        guard var p = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return crc }
        var left = bytes.count
        var c = ~crc
        tables.withUnsafeBufferPointer { t in
            let t = t.baseAddress!
            while left >= 8 {
                let lo = c ^ (UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24)
                let hi = UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24
                c = t[7 * 256 + Int(lo & 0xFF)] ^ t[6 * 256 + Int((lo >> 8) & 0xFF)]
                    ^ t[5 * 256 + Int((lo >> 16) & 0xFF)] ^ t[4 * 256 + Int(lo >> 24)]
                    ^ t[3 * 256 + Int(hi & 0xFF)] ^ t[2 * 256 + Int((hi >> 8) & 0xFF)]
                    ^ t[256 + Int((hi >> 16) & 0xFF)] ^ t[Int(hi >> 24)]
                p += 8
                left -= 8
            }
            while left > 0 {
                c = (c >> 8) ^ t[Int((c ^ UInt32(p.pointee)) & 0xFF)]
                p += 1
                left -= 1
            }
        }
        return ~c
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBytes { update(0, $0) }
    }

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { update(0, $0) }
    }
}

typealias SevenZipCRC = CRC32
