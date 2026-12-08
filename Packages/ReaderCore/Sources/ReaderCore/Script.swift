import Foundation

/// Which way a paragraph or a run of text is read.
public enum TextDirection: UInt8, Hashable, Sendable, Codable {
    case ltr, rtl
}

/// Facts about the scripts text is written in, from the characters alone: which way it runs, whether its words are
/// spaced, whether its letters join. Used by the renderer, which must set every script the same way whatever
/// format the book came in.
public enum Script {
    // MARK: Direction

    /// The direction a character forces on its paragraph, for the characters Unicode calls strong (bidi classes L,
    /// R and AL); nil for digits, punctuation, spaces and marks, which take the direction of what is around them.
    public static func strongDirection(of scalar: Unicode.Scalar) -> TextDirection? {
        let value = scalar.value
        if isRightToLeftBlock(value) {
            // Inside the right-to-left blocks, digits (AN) and marks (NSM) are not strong.
            if (0x0660...0x0669).contains(value) || (0x06F0...0x06F9).contains(value) || value == 0x066B || value == 0x066C { return nil }
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark, .format, .control, .decimalNumber, .spaceSeparator: return nil
            default: return .rtl
            }
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return .ltr
        default: return nil
        }
    }

    /// The blocks whose letters run right to left: Hebrew, Arabic, Syriac, Thaana, N'Ko, Samaritan, Mandaic, their
    /// supplements and presentation forms, and the right-to-left ranges outside the basic plane.
    @inline(__always)
    static func isRightToLeftBlock(_ value: UInt32) -> Bool {
        (0x0590...0x08FF).contains(value) || (0xFB1D...0xFDFF).contains(value) || (0xFE70...0xFEFF).contains(value)
            || (0x10800...0x10FFF).contains(value) || (0x1E800...0x1EFFF).contains(value)
    }

    /// The direction of a paragraph by its first strong character, as the Unicode bidi algorithm finds it (UAX #9 rules
    /// P2 and P3): characters between an isolate initiator and its matching close are passed over. Nil when the text
    /// holds no strong character at all.
    public static func direction(of text: some StringProtocol) -> TextDirection? {
        var isolates = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x2066, 0x2067, 0x2068:
                isolates += 1
                continue
            case 0x2069:
                if isolates > 0 { isolates -= 1 }
                continue
            case 0x2029, 0x0A, 0x0D:
                // A paragraph ends here: nothing after it says anything about this one.
                return nil
            default:
                break
            }
            if isolates > 0 { continue }
            if let direction = strongDirection(of: scalar) { return direction }
        }
        return nil
    }

    /// True when the text holds any letter of a right-to-left script.
    public static func hasRightToLeft(_ text: some StringProtocol) -> Bool {
        text.unicodeScalars.contains { isRightToLeftBlock($0.value) && strongDirection(of: $0) == .rtl }
    }

    // MARK: Spacing

    /// Characters of scripts that are written without spaces between words: Han ideographs, kana, Bopomofo, CJK
    /// punctuation and full-width forms, Thai, Lao, Khmer, Myanmar. Their lines may break between any two characters
    /// (with kinsoku rules for CJK), a wrapped line is joined to the next without a space, and justification spreads
    /// the spare room between their characters. Hangul is spaced like Latin and is not one of them.
    @inline(__always)
    public static func isUnspaced(_ value: UInt32) -> Bool {
        switch value {
        case 0x0E00...0x0EFF: return true                     // Thai, Lao
        case 0x1000...0x109F: return true                     // Myanmar
        case 0x1780...0x17FF, 0x19E0...0x19FF: return true    // Khmer
        case 0x2E80...0x2FDF: return true                     // CJK radicals, Kangxi
        case 0x3000: return false                             // the ideographic space is a space
        case 0x3001...0x303F: return true                     // CJK punctuation
        case 0x3040...0x31FF: return true                     // kana, Bopomofo, kanbun, katakana extensions
        case 0x3200...0x33FF: return true                     // enclosed CJK, compatibility
        case 0x3400...0x4DBF, 0x4E00...0x9FFF: return true    // Han
        case 0xF900...0xFAFF: return true                     // compatibility ideographs
        case 0xFE30...0xFE4F: return true                     // CJK compatibility forms
        case 0xFF01...0xFF60, 0xFFE0...0xFFE6: return true    // full-width forms
        case 0xFF61...0xFF9F: return true                     // half-width katakana and punctuation
        case 0x20000...0x3FFFF: return true                   // Han, supplementary planes
        default: return false
        }
    }

    /// The same for a UTF-16 unit; a surrogate counts as unspaced when it is half of a supplementary ideograph (the
    /// planes the CJK extensions live in), as the setter sees units one at a time.
    @inline(__always)
    public static func isUnspaced(unit: UInt16) -> Bool {
        if unit >= 0xD840 && unit <= 0xD8BF { return true }   // high surrogates of planes 2 and 3
        if unit >= 0xD800 && unit <= 0xDFFF { return false }
        return isUnspaced(UInt32(unit))
    }

    /// An Arabic letter that joins only the letter before it (Unicode joining type R): "ا", "أ", "د", "ذ", "ر", "ز", "و",
    /// "ة" and their kin. A word cut just after one keeps every letter in the shape it has whole.
    public static func joinsOnlyBefore(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x0622...0x0625, 0x0627, 0x0629, 0x062F...0x0632, 0x0648, 0x0671...0x0673, 0x0675...0x0677, 0x0688...0x0699,
             0x06C0, 0x06C3...0x06CB, 0x06CD, 0x06CF, 0x06D2, 0x06D3, 0x06D5, 0x06EE, 0x06EF, 0x0759...0x075B, 0x076B, 0x076C,
             0x0771, 0x0773, 0x0774, 0x0778, 0x0779:
            return true
        default:
            return false
        }
    }

    // MARK: Shaping

    /// Scripts whose letters join or combine into clusters, so a word must be shaped in one face and never faked
    /// bold by stroking: Arabic, Hebrew points, Syriac, Thaana, N'Ko, Mandaic, Mongolian and the Indic scripts.
    @inline(__always)
    public static func needsShaping(_ value: UInt32) -> Bool {
        switch value {
        case 0x0590...0x08FF: return true                     // Hebrew to Arabic Extended-A
        case 0x0900...0x0DFF: return true                     // Devanagari to Sinhala
        case 0x0F00...0x0FFF: return true                     // Tibetan
        case 0x1000...0x109F: return true                     // Myanmar
        case 0x1780...0x18AF: return true                     // Khmer, Mongolian
        case 0xA8E0...0xA8FF, 0xA980...0xA9DF: return true    // Devanagari Extended, Javanese
        case 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true    // presentation forms
        case 0x10A00...0x10A5F, 0x1E900...0x1E95F: return true // Kharoshthi, Adlam
        default: return false
        }
    }

    /// True when the text has any character of a joining or Indic script.
    public static func hasShapedScript(_ text: some StringProtocol) -> Bool {
        text.unicodeScalars.contains { needsShaping($0.value) }
    }

    // MARK: Line breaking (kinsoku)

    /// Characters a line must not start with in CJK text: closing brackets and quotes, the full stop and comma, small
    /// kana, the prolonged sound mark and iteration marks (JIS X 4051 classes 2, 5, 6 and 7, and the Chinese rules).
    public static func mustNotStartLine(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x3001, 0x3002, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF01, 0x30FB, 0xFF65: return true  // 、。，．：；？！・
        case 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x3019, 0x301B, 0x301E, 0x301F: return true
        case 0xFF09, 0xFF3D, 0xFF5D, 0xFF60, 0x2019, 0x201D, 0x00BB, 0x203A: return true                 // ）］｝｠’”»›
        case 0x3005, 0x303B, 0x309D, 0x309E, 0x30FD, 0x30FE, 0x30FC, 0xFF70: return true                 // 々〻ゝゞヽヾー
        case 0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308E, 0x3095, 0x3096: return true
        case 0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30EE, 0x30F5, 0x30F6: return true
        case 0x31F0...0x31FF: return true                                                                // small katakana
        case 0xFE50, 0xFE51, 0xFE52, 0xFE54, 0xFE55, 0xFE56, 0xFE57, 0xFE5A, 0xFE5C, 0xFE5E: return true
        case 0x2026, 0x2025: return true                                                                 // … ‥
        default: return false
        }
    }

    /// Characters a line must not end with: opening brackets and quotes.
    public static func mustNotEndLine(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x3018, 0x301A, 0x301D: return true // 〈《「『【〔〖〘〚〝
        case 0xFF08, 0xFF3B, 0xFF5B, 0xFF5F, 0x2018, 0x201C, 0x00AB, 0x2039: return true                 // （［｛｟‘“«‹
        case 0xFE59, 0xFE5B, 0xFE5D: return true
        default: return false
        }
    }
}
