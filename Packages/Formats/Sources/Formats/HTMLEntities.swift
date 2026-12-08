import Foundation

/// Named and numeric character references of HTML/XHTML, and zero-copy UTF-8 preparation for `XMLParser`.
enum HTMLEntities {
    /// Name to character. The five names XML defines itself are left to the parser in XML mode.
    static let table: [String: String] = {
        var table: [String: String] = [:]
        func add(_ name: Substring, _ code: UInt32) {
            if let scalar = Unicode.Scalar(code) { table[String(name)] = String(Character(scalar)) }
        }
        // U+00A0 to U+00FF, in order.
        let latin = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml \
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """
        for (offset, name) in latin.split(separator: " ").enumerated() { add(name, 0xA0 + UInt32(offset)) }
        // U+0391 to U+03A9; there is no letter at U+03A2.
        let greek = "Alpha Beta Gamma Delta Epsilon Zeta Eta Theta Iota Kappa Lambda Mu Nu Xi Omicron Pi Rho - Sigma Tau Upsilon Phi Chi Psi Omega"
        for (offset, name) in greek.split(separator: " ").enumerated() where name != "-" {
            add(name, 0x391 + UInt32(offset))
            add(Substring(name.prefix(1).lowercased() + name.dropFirst()), 0x3B1 + UInt32(offset))
        }
        let others = """
        sigmaf 3C2 thetasym 3D1 upsih 3D2 piv 3D6 OElig 152 oelig 153 Scaron 160 scaron 161 Yuml 178 fnof 192 \
        circ 2C6 tilde 2DC ensp 2002 emsp 2003 numsp 2007 puncsp 2008 thinsp 2009 hairsp 200A zwnj 200C zwj 200D \
        lrm 200E rlm 200F hyphen 2010 dash 2010 ndash 2013 mdash 2014 horbar 2015 lsquo 2018 rsquo 2019 sbquo 201A \
        ldquo 201C rdquo 201D bdquo 201E dagger 2020 Dagger 2021 bull 2022 hellip 2026 permil 2030 prime 2032 \
        Prime 2033 lsaquo 2039 rsaquo 203A oline 203E frasl 2044 euro 20AC image 2111 weierp 2118 real 211C \
        numero 2116 trade 2122 ohm 2126 alefsym 2135 larr 2190 uarr 2191 rarr 2192 darr 2193 harr 2194 crarr 21B5 \
        lArr 21D0 uArr 21D1 rArr 21D2 dArr 21D3 hArr 21D4 forall 2200 part 2202 exist 2203 empty 2205 nabla 2207 \
        isin 2208 notin 2209 ni 220B prod 220F sum 2211 minus 2212 lowast 2217 radic 221A prop 221D infin 221E \
        ang 2220 and 2227 or 2228 cap 2229 cup 222A int 222B there4 2234 sim 223C cong 2245 asymp 2248 ne 2260 \
        equiv 2261 le 2264 ge 2265 sub 2282 sup 2283 nsub 2284 sube 2286 supe 2287 oplus 2295 otimes 2297 \
        perp 22A5 sdot 22C5 lceil 2308 rceil 2309 lfloor 230A rfloor 230B lang 2329 rang 232A loz 25CA \
        starf 2605 star 2606 phone 260E female 2640 male 2642 spades 2660 clubs 2663 hearts 2665 diams 2666 \
        check 2713 cross 2717
        """
        let words = others.split(separator: " ")
        for index in stride(from: 0, to: words.count - 1, by: 2) {
            if let code = UInt32(words[index + 1], radix: 16) { add(words[index], code) }
        }
        return table
    }()

    static let builtInMap: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"]
    private static let builtIn: Set<String> = ["amp", "lt", "gt", "quot", "apos"]
    private static let escaped = Array("&amp;".utf8)
    nonisolated(unsafe) private static let xmlEncodingPattern = /<\?xml\b([^?]*?)\bencoding\s*=\s*["']([^"']*)["']/

    /// Rewrites an HTML/XHTML byte stream into UTF-8 XML with valid character references:
    /// - Non-UTF-8 inputs (UTF-16 or legacy 8-bit encodings like `windows-1251` / `iso-8859-1`) are transcoded to UTF-8.
    /// - Valid UTF-8 inputs with no `&` or illegal XML 1.0 control bytes are returned as-is with zero allocation.
    /// - Known named references become UTF-8 characters; unknown ones and malformed `&#...` become `&amp;...`;
    ///   `&#128;`...`&#159;` map through Windows-1252; illegal XML 1.0 characters and surrogates are stripped.
    static func replacingNamed(in data: Data) -> Data {
        guard !data.isEmpty else { return data }
        let scan = scanUTF8(data)
        let utf8Data: Data
        if scan.valid {
            if !scan.needsRewrite && !hasNonUTF8XMLProlog(data) {
                return data
            }
            utf8Data = hasNonUTF8XMLProlog(data) ? normalizeXMLPrologEncoding(data) : data
        } else {
            utf8Data = normalizeXMLPrologEncoding(Data(decodeText(data).utf8))
        }
        return rewriteUTF8(utf8Data)
    }

    /// The text of markup that is not valid UTF-8. When the bytes are almost all well-formed UTF-8 (or
    /// mostly so and the page declares UTF-8), only the damaged bytes become U+FFFD; guessing a single-byte
    /// encoding there would garble every other letter. UTF-16 and legacy pages are decoded as before.
    static func decodeText(_ data: Data) -> String {
        // UTF-16 text of ASCII letters is also valid UTF-8 (with NULs), so it is told apart first.
        guard !startsAsUTF16(data) else { return DocumentSupport.decodeHTML(data) }
        if let text = String(data: data, encoding: .utf8) { return text }
        let shape = utf8Shape(data)
        let declaresUTF8 = DocumentSupport.sniffCharset(data).flatMap(DocumentSupport.encoding(named:)) == .utf8
        // Single-byte text almost never forms a valid sequence, so a few bad bytes among many good ones (even in a
        // mostly ASCII chapter with only some quotes and dashes) still mean damaged UTF-8.
        if shape.valid > 0, shape.invalid * 4 <= shape.valid || (declaresUTF8 && shape.invalid <= shape.valid) {
            return String(decoding: data, as: UTF8.self)
        }
        return DocumentSupport.decodeHTML(data)
    }

    private static func startsAsUTF16(_ data: Data) -> Bool {
        let b = Array(data.prefix(4))
        if b.count >= 2, (b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF) { return true }
        return b.count == 4 && ((b[0] != 0 && b[1] == 0 && b[2] != 0 && b[3] == 0)
            || (b[0] == 0 && b[1] != 0 && b[2] == 0 && b[3] != 0))
    }

    /// Well-formed multibyte sequences and malformed bytes. Text in a single-byte encoding rarely forms a
    /// valid sequence at all, while a damaged UTF-8 chapter has a few bad bytes among many good ones.
    static func utf8Shape(_ data: Data) -> (valid: Int, invalid: Int) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let count = b.count
            var valid = 0
            var invalid = 0
            var i = 0
            while i < count {
                let b0 = b[i]
                if b0 < 0x80 { i += 1; continue }
                let length = b0 >= 0xC2 && b0 <= 0xDF ? 2 : b0 >= 0xE0 && b0 <= 0xEF ? 3 : b0 >= 0xF0 && b0 <= 0xF4 ? 4 : 0
                var ok = length > 0 && i + length <= count
                if ok {
                    for k in 1..<length where (b[i + k] & 0xC0) != 0x80 { ok = false; break }
                }
                if ok {
                    valid += 1
                    i += length
                } else {
                    invalid += 1
                    i += 1
                }
            }
            return (valid, invalid)
        }
    }

    /// Zero-allocation RFC 3629 UTF-8 validator that also detects UTF-16 streams, `&`, and illegal XML 1.0 bytes.
    static func scanUTF8(_ data: Data) -> (valid: Bool, needsRewrite: Bool) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let count = raw.count
            guard count > 0, let b = raw.bindMemory(to: UInt8.self).baseAddress else { return (true, false) }
            // UTF-16 with or without BOM must be decoded as UTF-16 rather than treated as UTF-8 with NULs.
            if count >= 2, (b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF) {
                return (false, true)
            }
            if count >= 4, (b[0] != 0 && b[1] == 0 && b[2] != 0 && b[3] == 0)
                || (b[0] == 0 && b[1] != 0 && b[2] == 0 && b[3] != 0) {
                return (false, true)
            }
            var i = 0
            var needsRewrite = false
            while i < count {
                let b0 = b[i]
                if b0 < 0x80 {
                    if b0 == 0x26 || (b0 < 0x20 && b0 != 0x09 && b0 != 0x0A && b0 != 0x0D) {
                        needsRewrite = true
                    }
                    i &+= 1
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i &+ 1 < count, (b[i &+ 1] & 0xC0) == 0x80 else { return (false, false) }
                    i &+= 2
                } else if b0 >= 0xE0 && b0 <= 0xEF {
                    guard i &+ 2 < count else { return (false, false) }
                    let b1 = b[i &+ 1], b2 = b[i &+ 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return (false, false) }
                    if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) { return (false, false) }
                    if b0 == 0xEF && b1 == 0xBF && (b2 == 0xBE || b2 == 0xBF) { needsRewrite = true }
                    i &+= 3
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard i &+ 3 < count else { return (false, false) }
                    let b1 = b[i &+ 1], b2 = b[i &+ 2], b3 = b[i &+ 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return (false, false) }
                    if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) { return (false, false) }
                    i &+= 4
                } else {
                    return (false, false)
                }
            }
            return (true, needsRewrite)
        }
    }

    /// True when an `<?xml ...?>` prolog declares a non-UTF-8 encoding (which would mislead `XMLParser` after transcoding).
    /// How far into a document an XML declaration is looked for.
    private static let prologWindow = 200

    private static func hasNonUTF8XMLProlog(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let count = min(raw.count, prologWindow)
            guard count >= 6, let b = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var i = (count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) ? 3 : 0
            while i < count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
            guard i + 5 <= count, b[i] == 0x3C, b[i + 1] == 0x3F,
                  (b[i + 2] | 0x20) == 0x78, (b[i + 3] | 0x20) == 0x6D, (b[i + 4] | 0x20) == 0x6C else {
                return false
            }
            let head = String(decoding: UnsafeBufferPointer(start: b + i, count: count - i), as: UTF8.self)
            guard let match = head.firstMatch(of: xmlEncodingPattern) else { return false }
            let enc = match.2.lowercased()
            return enc != "utf-8" && enc != "utf8"
        }
    }

    /// Rewrites the declared encoding to UTF-8. Only the declaration itself, up to its `?>`, is decoded and
    /// replaced, so the bytes after it are kept exactly and no multibyte character is ever cut.
    private static func normalizeXMLPrologEncoding(_ data: Data) -> Data {
        let window = data.prefix(prologWindow)
        guard window.count >= 6 else { return data }
        var end: Data.Index?
        var index = window.startIndex
        while index + 1 < window.endIndex {
            if window[index] == 0x3F, window[index + 1] == 0x3E { end = index + 2; break }
            index += 1
        }
        guard let end else { return data }
        let head = String(decoding: data[data.startIndex..<end], as: UTF8.self)
        guard let match = head.firstMatch(of: xmlEncodingPattern) else { return data }
        let enc = match.2.lowercased()
        guard enc != "utf-8" && enc != "utf8" else { return data }
        let replaced = head.replacing(xmlEncodingPattern, with: { "<?xml\($0.1)encoding=\"UTF-8\"" })
        var out = Data(replaced.utf8)
        out.append(data[end...])
        return out
    }

    private static func rewriteUTF8(_ data: Data) -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(data.count + 16)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let count = bytes.count
            var index = 0
            var inCDATA = false
            while index < count {
                let byte = bytes[index]
                // Drop raw illegal XML 1.0 control bytes and U+FFFE / U+FFFF noncharacters.
                if byte < 0x20, byte != 0x09, byte != 0x0A, byte != 0x0D {
                    index += 1
                    continue
                }
                if byte == 0xEF, index + 2 < count, bytes[index + 1] == 0xBF,
                   bytes[index + 2] == 0xBE || bytes[index + 2] == 0xBF {
                    index += 3
                    continue
                }
                if inCDATA {
                    if byte == 0x5D, index + 2 < count, bytes[index + 1] == 0x5D, bytes[index + 2] == 0x3E { inCDATA = false }
                    output.append(byte)
                    index += 1
                    continue
                }
                if byte == 0x3C, index + 8 < count, bytes[index + 1] == 0x21, bytes[index + 2] == 0x5B,
                   bytes[index + 3] == 0x43, bytes[index + 4] == 0x44, bytes[index + 5] == 0x41,
                   bytes[index + 6] == 0x54, bytes[index + 7] == 0x41, bytes[index + 8] == 0x5B {
                    inCDATA = true
                }
                guard byte == 0x26 else {
                    output.append(byte)
                    index += 1
                    continue
                }
                // "&name;" or "&#123;" / "&#x1A;"; anything malformed becomes "&amp;...".
                var end = index + 1
                if end < count, bytes[end] == 0x23 { end += 1 }
                while end < count, end - index <= 32, Self.isNameByte(bytes[end]) { end += 1 }
                guard end < count, bytes[end] == 0x3B, end > index + 1 else {
                    output.append(contentsOf: Self.escaped)
                    index += 1
                    continue
                }
                if bytes[index + 1] == 0x23 {
                    // Validate numeric character reference: &#digits; or &#xhex;.
                    var cursor = index + 2
                    let hex = cursor < end && (bytes[cursor] == 0x78 || bytes[cursor] == 0x58)
                    if hex { cursor += 1 }
                    guard cursor < end else {
                        // "&#;" or "&#x;"
                        output.append(contentsOf: Self.escaped)
                        index += 1
                        continue
                    }
                    var value: UInt32 = 0
                    var validDigits = true
                    while cursor < end {
                        let b = bytes[cursor]
                        let digit: UInt32
                        if b >= 0x30 && b <= 0x39 {
                            digit = UInt32(b - 0x30)
                        } else if hex && b >= 0x61 && b <= 0x66 {
                            digit = UInt32(b - 0x61 + 10)
                        } else if hex && b >= 0x41 && b <= 0x46 {
                            digit = UInt32(b - 0x41 + 10)
                        } else {
                            validDigits = false
                            break
                        }
                        value = min(0x11_0000, value &* (hex ? 16 : 10) &+ digit)
                        cursor += 1
                    }
                    guard validDigits else {
                        output.append(contentsOf: Self.escaped)
                        index += 1
                        continue
                    }
                    if (0x80...0x9F).contains(value) {
                        let mapped = FormatSupport.windows1252Scalar(value)
                        if mapped >= 0xA0, let scalar = Unicode.Scalar(mapped) {
                            output.append(contentsOf: String(Character(scalar)).utf8)
                        }
                        index = end + 1
                        continue
                    }
                    if DocumentSupport.isXMLCharacter(value) {
                        output.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[index...end]))
                    }
                    // Illegal XML 1.0 control chars, surrogates (0xD800...0xDFFF), 0xFFFE/0xFFFF, and > 0x10FFFF are stripped.
                    index = end + 1
                    continue
                }
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[(index + 1)..<end]), as: UTF8.self)
                if builtIn.contains(name) {
                    output.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[index...end]))
                    index = end + 1
                } else if let character = table[name] {
                    output.append(contentsOf: character.utf8)
                    index = end + 1
                } else {
                    output.append(contentsOf: Self.escaped)
                    index += 1
                }
            }
        }
        return Data(output)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    // MARK: Plain-text entity decoding

    /// Replaces `&amp;`, `&#169;`, `&#146;` (Windows-1252), `&nbsp;` and other HTML entities in plain text.
    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&", let end = decodeReferenceEnd(in: text, at: index) {
                let body = text[text.index(after: index)..<text.index(before: end)]
                if body.hasPrefix("#") {
                    let digits = body.dropFirst()
                    let hex = digits.first == "x" || digits.first == "X"
                    let rawDigits = hex ? digits.dropFirst() : digits
                    if let raw = UInt32(rawDigits, radix: hex ? 16 : 10) {
                        let mapped = FormatSupport.windows1252Scalar(raw)
                        if DocumentSupport.isXMLCharacter(mapped), let scalar = Unicode.Scalar(mapped) {
                            result.unicodeScalars.append(scalar)
                        }
                    }
                } else if let known = builtInMap[String(body)] ?? table[String(body)] {
                    result += known
                } else {
                    result += text[index..<end]
                }
                index = end
                continue
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    /// End of a reference valid in XML attribute/text output (`referenceEnd` rejects non-XML numeric references).
    static func referenceEnd(in text: String, at index: String.Index) -> String.Index? {
        guard let end = decodeReferenceEnd(in: text, at: index) else { return nil }
        let body = text[text.index(after: index)..<text.index(before: end)]
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let hex = digits.first == "x" || digits.first == "X"
            let rawDigits = hex ? digits.dropFirst() : digits
            guard let value = UInt32(rawDigits, radix: hex ? 16 : 10), DocumentSupport.isXMLCharacter(value) else {
                return nil
            }
        }
        return end
    }

    private static func decodeReferenceEnd(in text: String, at index: String.Index) -> String.Index? {
        var cursor = text.index(after: index)
        var length = 0
        var numeric = false
        var hex = false
        if cursor < text.endIndex, text[cursor] == "#" {
            numeric = true
            cursor = text.index(after: cursor)
            if cursor < text.endIndex, text[cursor] == "x" || text[cursor] == "X" {
                hex = true
                cursor = text.index(after: cursor)
            }
        }
        while cursor < text.endIndex, length < 32, text[cursor].isASCII {
            let ch = text[cursor]
            if numeric {
                let ok = ch.isNumber || (hex && ((ch >= "a" && ch <= "f") || (ch >= "A" && ch <= "F")))
                if !ok { break }
            } else if !(ch.isLetter || ch.isNumber) {
                break
            }
            cursor = text.index(after: cursor)
            length += 1
        }
        guard length > 0, cursor < text.endIndex, text[cursor] == ";" else { return nil }
        return text.index(after: cursor)
    }
}
