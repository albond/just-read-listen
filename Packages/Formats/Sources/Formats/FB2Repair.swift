import Foundation

/// Rewrites an FB2 file that is not well-formed XML into a well-formed one, keeping the text.
enum FB2Repair {
    /// The tags that shape the book, kept as they are; everything else in the text goes.
    private static let kept: Set<String> = ["body", "section", "title", "p", "epigraph", "poem", "stanza", "v", "cite",
                                            "subtitle", "empty-line", "image", "text-author", "annotation", "date"]
    /// Tags that only style the text, of FB2 or of the HTML some books were made from: left out, their words kept.
    private static let styling: Set<String> = ["strong", "emphasis", "style", "a", "sup", "sub", "strikethrough", "code",
                                               "b", "i", "u", "s", "em", "small", "big", "span", "div", "font", "center",
                                               "table", "tbody", "thead", "tr", "td", "th", "img", "hr", "ul", "ol", "li",
                                               "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "html", "head", "meta"]
    /// Tags that can't hold themselves: a new one closes the one before.
    private static let flat: Set<String> = ["p", "v", "subtitle", "text-author"]
    nonisolated(unsafe) private static let encodingAttributePattern = /encoding\s*=\s*["']([^"']*)["']/

    /// The file mended, or nil when it is not text it can read.
    static func mend(_ data: Data) -> Data? {
        guard let decoded = decode(data) else { return nil }
        // Characters XML does not allow at all, as a space.
        let text = String(String.UnicodeScalarView(decoded.unicodeScalars.map { scalar in
            let value = scalar.value
            let allowed = value >= 0x20 ? !(0xFFFE...0xFFFF).contains(value) : [0x09, 0x0A, 0x0D].contains(value)
            return allowed ? scalar : " "
        }))
        let source = text as NSString
        // The bodies are laid out again; so is each annotation in the description, the rest of which is mostly
        // well made. The pictures after the bodies are plain base64.
        let bodyStart = source.range(of: "<body").location
        guard bodyStart != NSNotFound else { return nil }
        let binary = source.range(of: "<binary", options: [], range: NSRange(location: bodyStart, length: source.length - bodyStart)).location
        let bodyEnd = binary == NSNotFound ? source.length : binary
        var head = source.substring(to: bodyStart)
        let bodies = source.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
        var tail = source.substring(from: bodyEnd)
        if let close = tail.range(of: "</FictionBook>") { tail.removeSubrange(close) }

        // The text is written out as UTF-8 whatever it was read as.
        head = head.replacing(Self.encodingAttributePattern, with: "encoding=\"UTF-8\"")
        return (mendAnnotations(in: head) + markup(bodies) + mendBinaries(in: tail) + "</FictionBook>").data(using: .utf8)
    }

    /// Sanitizes attributes on `<binary ...>` opening tags in the tail section while keeping base64 payloads untouched.
    private static func mendBinaries(in tail: String) -> String {
        guard !tail.isEmpty else { return "" }
        var out = ""
        var rest = Substring(tail)
        while let open = rest.range(of: "<binary", options: [.caseInsensitive]),
              let close = rest[open.upperBound...].firstIndex(of: ">") {
            out += rest[..<open.lowerBound]
            let rawAttrs = rest[open.upperBound..<close]
            let selfClosing = rawAttrs.last == "/"
            let attrSlice = selfClosing ? rawAttrs.dropLast() : rawAttrs
            out += "<binary" + sanitizeAttributes(attrSlice) + (selfClosing ? "/>" : ">")
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return out
    }

    /// The file's text in the encoding it declares; with none, UTF-8, else Windows-1251. A UTF-8 file with a
    /// few broken bytes keeps the rest of its letters.
    static func decode(_ data: Data) -> String? {
        let start = data.prefix(300)
        if let header = String(data: start, encoding: .ascii) ?? String(data: start, encoding: .isoLatin1),
           let match = header.firstMatch(of: Self.encodingAttributePattern) {
            let name = String(match.1)
            let found = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if found != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(found))
                if encoding == .utf8 { return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self) }
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        // Mostly UTF-8 with a few broken bytes, or a Cyrillic single-byte file that says nothing.
        let lossy = String(decoding: data, as: UTF8.self)
        let broken = lossy.unicodeScalars.lazy.filter { $0 == "\u{FFFD}" }.count
        if broken * 100 < max(lossy.unicodeScalars.count, 1) { return lossy }
        return String(data: data, encoding: .windowsCP1251)
    }

    /// Each `<annotation>…</annotation>` of the description laid out again; the rest left as it is, apart
    /// from stray `&`.
    private static func mendAnnotations(in head: String) -> String {
        var out = ""
        var rest = Substring(head)
        while let open = rest.range(of: "<annotation"), let close = rest.range(of: "</annotation>", range: open.upperBound..<rest.endIndex) {
            out += escapeAmpersands(String(rest[..<open.lowerBound]))
            out += markup(String(rest[open.lowerBound..<close.upperBound]))
            rest = rest[close.upperBound...]
        }
        return out + escapeAmpersands(String(rest))
    }

    /// Book text laid out again as well-formed FB2.
    private static func markup(_ text: String) -> String {
        var out = ""
        var open: [String] = []
        let scanner = text as NSString
        let length = scanner.length
        var index = 0
        func close(_ name: String) {
            out += "</\(name)>"
            open.removeLast()
        }
        func find(_ marker: String, from start: Int) -> Int? {
            guard start <= length else { return nil }
            let found = scanner.range(of: marker, options: [], range: NSRange(location: start, length: length - start)).location
            return found == NSNotFound ? nil : found
        }
        while index < length {
            guard let next = find("<", from: index) else {
                out += escapeAmpersands(scanner.substring(from: index))
                break
            }
            if next > index { out += escapeAmpersands(scanner.substring(with: NSRange(location: index, length: next - index))) }
            let rest = scanner.substring(with: NSRange(location: next, length: min(9, length - next)))
            // A comment, a CDATA section or an instruction ends at its own marker, not at the first ">".
            if rest.hasPrefix("<!--") {
                index = find("-->", from: next + 4).map { $0 + 3 } ?? length
                continue
            }
            if rest.hasPrefix("<![CDATA[") {
                let end = find("]]>", from: next + 9) ?? length
                let inner = scanner.substring(with: NSRange(location: next + 9, length: end - next - 9))
                out += escapeAmpersands(inner.replacingOccurrences(of: "&", with: "&amp;")).replacingOccurrences(of: "<", with: "&lt;")
                index = min(end + 3, length)
                continue
            }
            if rest.hasPrefix("<?") || rest.hasPrefix("<!") {
                index = find(">", from: next + 1).map { $0 + 1 } ?? length
                continue
            }
            // A "<" starts a tag only when a name or "/" follows and the tag closes before another "<" opens;
            // anything else is a "<" in the text ("a<b", "<<hello>>", "<3").
            let first = length > next + 1 ? scanner.character(at: next + 1) : 0
            let startsName = first == 0x2F || (first < 0x80 && (Character(UnicodeScalar(UInt8(first))).isLetter))
            guard startsName, let end = find(">", from: next + 1),
                  find("<", from: next + 1).map({ $0 > end }) ?? true else {
                out += "&lt;"
                index = next + 1
                continue
            }
            let tag = scanner.substring(with: NSRange(location: next + 1, length: end - next - 1))
            let closing = tag.hasPrefix("/")
            let selfClosing = tag.hasSuffix("/")
            let body = tag.trimmingCharacters(in: CharacterSet(charactersIn: "/")).trimmingCharacters(in: .whitespaces)
            let rawName = String(body.prefix { !$0.isWhitespace })
            let name = rawName.split(separator: ":").last.map { String($0).lowercased() } ?? ""
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
                out += "&lt;"
                index = next + 1
                continue
            }
            // A name no book markup has ("<<hello>>") is text.
            guard name == "br" || kept.contains(name) || styling.contains(name) else {
                out += "&lt;"
                index = next + 1
                continue
            }
            index = end + 1
            // A line break inside a paragraph is read as a space.
            if name == "br" { out += " "; continue }
            guard kept.contains(name) else { continue }
            if closing {
                guard let depth = open.lastIndex(of: name) else { continue }
                while open.count > depth { close(open[open.count - 1]) }
            } else {
                if flat.contains(name), let top = open.last, flat.contains(top) { close(top) }
                // A section or title starts outside any paragraph.
                if !flat.contains(name) { while let top = open.last, flat.contains(top) { close(top) } }
                let attributes = sanitizeAttributes(body.dropFirst(rawName.count))
                out += "<" + name + attributes + (selfClosing ? "/>" : ">")
                if !selfClosing { open.append(name) }
            }
        }
        while let top = open.last { close(top) }
        return out
    }

    /// Rewrites attributes of a kept tag into well-formed XML (`name="value"`), quoting unquoted values,
    /// discarding stray quotes or invalid names, deduplicating keys, and escaping `<`, `"`, and `&`.
    private static func sanitizeAttributes(_ raw: Substring) -> String {
        guard !raw.isEmpty else { return "" }
        var out = ""
        var seen: Set<String> = []
        var cursor = raw.startIndex
        let end = raw.endIndex
        func isSpace(_ ch: Character) -> Bool { ch.isWhitespace }
        func isValidAttrName(_ key: Substring) -> Bool {
            guard let first = key.first, (first.isASCII && first.isLetter) || first == "_" else { return false }
            var colons = 0
            for ch in key {
                if ch == ":" {
                    colons += 1
                    if colons > 1 { return false }
                } else if !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".")) {
                    return false
                }
            }
            return key.last != ":"
        }
        while cursor < end {
            let ch = raw[cursor]
            if isSpace(ch) || ch == "\"" || ch == "'" || ch == "=" || ch == "/" || ch == "<" {
                cursor = raw.index(after: cursor)
                continue
            }
            let nameStart = cursor
            while cursor < end {
                let c = raw[cursor]
                if isSpace(c) || c == "=" || c == "\"" || c == "'" || c == "<" || c == ">" || c == "/" { break }
                cursor = raw.index(after: cursor)
            }
            let attrName = raw[nameStart..<cursor]
            while cursor < end, isSpace(raw[cursor]) { cursor = raw.index(after: cursor) }
            var value = ""
            if cursor < end, raw[cursor] == "=" {
                cursor = raw.index(after: cursor)
                while cursor < end, isSpace(raw[cursor]) { cursor = raw.index(after: cursor) }
                if cursor < end, raw[cursor] == "\"" || raw[cursor] == "'" {
                    let quote = raw[cursor]
                    cursor = raw.index(after: cursor)
                    let valStart = cursor
                    while cursor < end, raw[cursor] != quote { cursor = raw.index(after: cursor) }
                    value = String(raw[valStart..<cursor])
                    if cursor < end { cursor = raw.index(after: cursor) }
                } else {
                    let valStart = cursor
                    while cursor < end, !isSpace(raw[cursor]) { cursor = raw.index(after: cursor) }
                    value = String(raw[valStart..<cursor])
                }
            }
            let key = String(attrName)
            guard isValidAttrName(attrName), seen.insert(key.lowercased()).inserted else { continue }
            let escaped = escapeAmpersands(value)
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            out += " \(key)=\"\(escaped)\""
        }
        return out
    }

    /// HTML names XML does not know, as the characters they stand for.
    private static let named: [String: String] = ["nbsp": "&#160;", "mdash": "&#8212;", "ndash": "&#8211;", "laquo": "&#171;",
                                                  "raquo": "&#187;", "hellip": "&#8230;", "copy": "&#169;", "bdquo": "&#8222;",
                                                  "ldquo": "&#8220;", "rdquo": "&#8221;", "lsquo": "&#8216;", "rsquo": "&#8217;"]
    private static let xmlNames: Set<String> = ["amp", "lt", "gt", "quot", "apos"]

    /// A numeric reference XML takes: decimal or hexadecimal, to a character XML allows.
    private static func isCharacterReference(_ name: String) -> Bool {
        guard name.hasPrefix("#") else { return false }
        let digits = name.dropFirst()
        let hex = digits.first == "x" || digits.first == "X"
        let number = hex ? digits.dropFirst() : digits
        guard !number.isEmpty, let value = UInt32(number, radix: hex ? 16 : 10) else { return false }
        return value == 0x9 || value == 0xA || value == 0xD || (0x20...0xD7FF).contains(value)
            || (0xE000...0xFFFD).contains(value) || (0x10000...0x10FFFF).contains(value)
    }

    /// `&` that starts no entity XML knows, written as one; an HTML name as its character.
    private static func escapeAmpersands(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semi = after.prefix(12).firstIndex(of: ";") {
                let name = String(after[..<semi])
                if xmlNames.contains(name) || isCharacterReference(name) {
                    result += "&" + name + ";"
                    rest = after[after.index(after: semi)...]
                    continue
                }
                if let character = named[name.lowercased()] {
                    result += character
                    rest = after[after.index(after: semi)...]
                    continue
                }
            }
            result += "&amp;"
            rest = after
        }
        return result + rest
    }
}
