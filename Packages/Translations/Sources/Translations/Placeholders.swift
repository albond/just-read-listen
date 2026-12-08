/// Format placeholders of a localized string (`%@`, `%lld`, `%1$@`, `%.1f`, `%%`…), checked by argument index and
/// type: a translation may reorder arguments positionally (`%2$@ … %1$@`), but every argument must keep its type and
/// no unescaped `%` may remain. Strings without arguments are shown verbatim, so there a `%` is only text.
public enum Placeholders {
    /// Canonical ABI / argument type class of a format conversion specifier.
    private enum ArgumentKind: Equatable {
        case object
        case pointer
        case char
        case wideChar
        case cString
        case wideString
        case float
        case signedInt(String)
        case unsignedInt(String)
    }

    private struct ParsedSpecifier {
        var position: Int?
        var display: String
        var kind: ArgumentKind
    }

    /// Parses one `%` sequence starting at `percent` (where `text[percent] == "%"`).
    /// Returns `nil` when `%` is not followed by `%` or a valid printf/Foundation specifier.
    private static func parseSpecifier(
        in text: String,
        after percent: String.Index
    ) -> (spec: ParsedSpecifier?, isLiteralPercent: Bool, next: String.Index)? {
        let afterPercent = text.index(after: percent)
        guard afterPercent < text.endIndex else { return nil }
        if text[afterPercent] == "%" {
            return (nil, true, text.index(after: afterPercent))
        }

        var cursor = afterPercent
        var position: Int?
        var posScan = cursor
        while posScan < text.endIndex, text[posScan].isASCII, text[posScan].isNumber {
            posScan = text.index(after: posScan)
        }
        if posScan > cursor, posScan < text.endIndex, text[posScan] == "$" {
            guard let parsed = Int(text[cursor..<posScan]), parsed >= 1 else { return nil }
            position = parsed
            cursor = text.index(after: posScan)
        }

        var flags = ""
        while cursor < text.endIndex, "-+ #'0".contains(text[cursor]) {
            flags.append(text[cursor])
            cursor = text.index(after: cursor)
        }

        var widthAndPrecision = ""
        while cursor < text.endIndex, text[cursor].isASCII, text[cursor].isNumber {
            widthAndPrecision.append(text[cursor])
            cursor = text.index(after: cursor)
        }
        if cursor < text.endIndex, text[cursor] == "." {
            widthAndPrecision.append(".")
            cursor = text.index(after: cursor)
            while cursor < text.endIndex, text[cursor].isASCII, text[cursor].isNumber {
                widthAndPrecision.append(text[cursor])
                cursor = text.index(after: cursor)
            }
        }

        var length = ""
        if cursor < text.endIndex {
            let modifier = text[cursor]
            if modifier == "h" || modifier == "l" {
                let next = text.index(after: cursor)
                if next < text.endIndex, text[next] == modifier {
                    length = String([modifier, modifier])
                    cursor = text.index(after: next)
                } else {
                    length = String(modifier)
                    cursor = next
                }
            } else if "qztj".contains(modifier) {
                length = String(modifier)
                cursor = text.index(after: cursor)
            }
        }

        guard cursor < text.endIndex else { return nil }
        let conversion = text[cursor]
        guard let kind = argumentKind(length: length, conversion: conversion) else { return nil }
        let display = "%" + flags + widthAndPrecision + length + String(conversion)
        return (ParsedSpecifier(position: position, display: display, kind: kind), false, text.index(after: cursor))
    }

    private static func argumentKind(length: String, conversion: Character) -> ArgumentKind? {
        let canonicalLength = length == "q" ? "ll" : length
        switch conversion {
        case "@":
            return length.isEmpty ? .object : nil
        case "p":
            return length.isEmpty ? .pointer : nil
        case "d", "i":
            return .signedInt(canonicalLength)
        case "D":
            return length.isEmpty ? .signedInt("l") : nil
        case "u", "x", "X", "o":
            return .unsignedInt(canonicalLength)
        case "U", "O":
            return length.isEmpty ? .unsignedInt("l") : nil
        case "f", "F", "e", "E", "g", "G", "a", "A":
            return (length.isEmpty || length == "l") ? .float : nil
        case "c":
            if length.isEmpty { return .char }
            if length == "l" { return .wideChar }
            return nil
        case "C":
            return length.isEmpty ? .wideChar : nil
        case "s":
            if length.isEmpty { return .cString }
            if length == "l" { return .wideString }
            return nil
        case "S":
            return length.isEmpty ? .wideString : nil
        default:
            return nil
        }
    }

    /// Parses all argument-consuming format specifiers keyed by 1-based argument index.
    /// Returns `nil` on any invalid/unescaped `%`, mixed positional and sequential specifiers, conflicting types for
    /// the same index, or missing/out-of-range positional indices.
    private static func parseArguments(_ text: String) -> [Int: ArgumentKind]? {
        var arguments: [Int: ArgumentKind] = [:]
        var sequential = 0
        var usedPositional = false
        var usedSequential = false
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "%" else {
                index = text.index(after: index)
                continue
            }
            guard let parsed = parseSpecifier(in: text, after: index) else { return nil }
            index = parsed.next
            if parsed.isLiteralPercent { continue }
            guard let spec = parsed.spec else { return nil }
            let position: Int
            if let explicit = spec.position {
                usedPositional = true
                position = explicit
            } else {
                usedSequential = true
                sequential += 1
                position = sequential
            }
            if let existing = arguments[position], existing != spec.kind {
                return nil
            }
            arguments[position] = spec.kind
        }
        if usedPositional && usedSequential {
            return nil
        }
        if let maxIndex = arguments.keys.max(), arguments.count != maxIndex {
            return nil
        }
        return arguments
    }

    /// The placeholders of `text`, without their positions, sorted.
    public static func of(_ text: String) -> [String] {
        var found: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "%" else {
                index = text.index(after: index)
                continue
            }
            if let parsed = parseSpecifier(in: text, after: index) {
                if parsed.isLiteralPercent {
                    found.append("%%")
                } else if let spec = parsed.spec {
                    found.append(spec.display)
                }
                index = parsed.next
            } else {
                index = text.index(after: index)
            }
        }
        return found.sorted()
    }

    /// Whether `text` holds an argument-consuming specifier, and whether it holds an escaped `%%`. A `%` that
    /// starts no valid specifier is plain text here, as it is in a string that is never formatted.
    private static func scanLiterally(_ text: String) -> (hasArgument: Bool, hasEscapedPercent: Bool) {
        var hasEscapedPercent = false
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "%" else {
                index = text.index(after: index)
                continue
            }
            guard let parsed = parseSpecifier(in: text, after: index) else {
                index = text.index(after: index)
                continue
            }
            // "100 % terminé": a space after the sign reads as the space flag, but in a string nobody formats it
            // is ordinary spacing, common in French and other languages.
            if parsed.spec != nil, text[text.index(after: index)] == " " {
                index = text.index(after: index)
                continue
            }
            if parsed.spec != nil { return (true, hasEscapedPercent) }
            hasEscapedPercent = true
            index = parsed.next
        }
        return (false, hasEscapedPercent)
    }

    /// Whether `translation` carries valid format specifiers matching every argument index and type of `source`.
    public static func match(_ source: String, _ translation: String) -> Bool {
        let sourceScan = scanLiterally(source)
        if !sourceScan.hasArgument {
            let translationScan = scanLiterally(translation)
            return !translationScan.hasArgument
                && (!translationScan.hasEscapedPercent || sourceScan.hasEscapedPercent)
        }
        guard let expected = parseArguments(source) else {
            return source == translation
        }
        guard let actual = parseArguments(translation) else {
            return false
        }
        return expected == actual
    }
}
