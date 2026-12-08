import CoreFoundation
import Foundation

/// Text encodings of help files. They were written on Windows in the ANSI code page of the book's language,
/// unless a page says otherwise in its `<meta charset>`.
enum CHMText {
    /// The ANSI code page of a Windows language code (LCID).
    static func codePage(locale: UInt32) -> UInt32 {
        let primary = locale & 0x3FF
        switch primary {
        case 0x19, 0x22, 0x02, 0x23, 0x2F, 0x3F, 0x40, 0x44, 0x50: return 1251
        case 0x1A:
            // Croatian, Serbian and Bosnian share a language number; the Cyrillic ones differ by sub-language.
            return [0x0C1A, 0x1C1A, 0x201A, 0x281A, 0x301A].contains(locale & 0xFFFF) ? 1251 : 1250
        case 0x15, 0x05, 0x1B, 0x0E, 0x24, 0x18, 0x1C: return 1250
        case 0x08: return 1253
        case 0x1F, 0x2C, 0x43: return 1254
        case 0x0D: return 1255
        case 0x01, 0x29, 0x20: return 1256
        case 0x25, 0x26, 0x27: return 1257
        case 0x2A: return 1258
        case 0x1E: return 874
        case 0x11: return 932
        case 0x04: return [0x0804, 0x1004].contains(locale & 0xFFFF) ? 936 : 950
        case 0x12: return 949
        default: return 1252
        }
    }

    static func encoding(locale: UInt32) -> String.Encoding {
        let cf = CFStringConvertWindowsCodepageToEncoding(codePage(locale: locale))
        guard cf != kCFStringEncodingInvalidId else { return .windowsCP1252 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// The language of a Windows language code, as a BCP 47 code ("en", "ru"), when known.
    static func language(locale: UInt32) -> String? {
        FormatSupport.windowsLanguage(locale)
    }

    /// Reads bytes as text: by a byte-order mark, else by the charset a page declares, else as UTF-8 when they
    /// are valid UTF-8, else in `fallback`. Never fails: as a last resort every byte is a Latin-1 character.
    static func decode(_ data: Data, fallback: String.Encoding, declared: Bool = true) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        if declared, let named = declaredEncoding(data) {
            if let text = String(data: data, encoding: named) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: fallback) { return text }
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    /// The encoding named by `charset=` near the start of a page, when Foundation knows it.
    static func declaredEncoding(_ data: Data) -> String.Encoding? {
        let head = data.prefix(4096)
        // Lower case ASCII is enough to find the name; the rest of the page does not matter here.
        let text = String(decoding: head.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : ($0 < 0x80 ? $0 : 0x20) }, as: UTF8.self)
        guard let found = text.range(of: "charset=") else { return nil }
        var name = text[found.upperBound...].drop { $0 == "\"" || $0 == "'" || $0 == " " }
        name = name.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":" || $0 == "." }
        guard !name.isEmpty else { return nil }
        let cf = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}
