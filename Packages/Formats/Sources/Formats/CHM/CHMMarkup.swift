import Foundation

/// The HTML of help files, which is the HTML of the late 1990s: tags in any case, attributes without quotes,
/// paragraphs and list items never closed, `&nbsp` without its semicolon. `xhtml` lays such a page out again
/// as well-formed XHTML for `HTMLBlocks`; `sitemap` reads the contents (.hhc) file; both share one scanner.
enum CHMMarkup {
    // MARK: Pages

    /// A page as a well-formed XHTML document, UTF-8. Styles and linked stylesheets go to its head; scripts,
    /// inline frames and form controls are left out; every word of text is kept.
    static func xhtml(_ text: String) -> Data {
        var writer = CHMPageWriter()
        var scanner = CHMScanner(Array(text.utf8))
        while let token = scanner.next() { writer.take(token, scanner.bytes) }
        return writer.finish()
    }

    /// The text of the page's `<title>`, with its spaces tidied; nil when it has none.
    static func title(_ text: String) -> String? {
        var scanner = CHMScanner(Array(text.utf8))
        while let token = scanner.next() {
            switch token {
            case .raw(let name, let range) where name == "title":
                let title = tidySpaces(CHMScanner.decodeText(scanner.bytes[range]))
                return title.isEmpty ? nil : title
            case .start(let tag) where tag.name == "body":
                return nil
            default:
                continue
            }
        }
        return nil
    }

    static func tidySpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: Contents

    /// One entry of a sitemap: the name shown and the page it opens, nested `depth` lists deep.
    struct SitemapEntry: Hashable, Sendable {
        var name: String
        var local: String?
        var depth: Int
    }

    /// The entries of a contents (.hhc) file in order: `<object type="text/sitemap">` with `<param>`s, nested
    /// in `<ul>` lists.
    static func sitemap(_ text: String) -> [SitemapEntry] {
        var scanner = CHMScanner(Array(text.utf8))
        var entries: [SitemapEntry] = []
        var depth = 0
        var current: (name: String?, local: String?)?
        while let token = scanner.next() {
            switch token {
            case .start(let tag):
                switch tag.name {
                case "ul": depth += 1
                case "object":
                    current = tag.value("type")?.lowercased().contains("sitemap") == true ? (nil, nil) : nil
                case "param":
                    guard current != nil, let name = tag.value("name")?.lowercased(), let value = tag.value("value") else { break }
                    if name == "name", current?.name == nil {
                        current?.name = tidySpaces(value)
                    } else if name == "local" || (name == "url" && current?.local == nil) {
                        let trimmed = value.trimmingCharacters(in: .whitespaces)
                        if !trimmed.isEmpty, current?.local == nil || name == "local" { current?.local = trimmed }
                    }
                default: break
                }
            case .end(let name):
                if name == "ul" { depth = max(0, depth - 1) }
                if name == "object", let entry = current {
                    if entry.name?.isEmpty == false || entry.local != nil {
                        entries.append(SitemapEntry(name: entry.name ?? "", local: entry.local, depth: max(depth, 1)))
                    }
                    current = nil
                }
            default:
                continue
            }
        }
        return entries
    }
}

// MARK: - Scanner

/// A start tag: its name in lower case and its attributes in order, values with their references decoded.
struct CHMTag {
    var name: String
    var attributes: [(name: String, value: String)]
    var selfClosing: Bool

    func value(_ name: String) -> String? { attributes.first { $0.name == name }?.value }
}

/// Cuts HTML into text, tags and the raw text of the elements that hold it (script, style, title, textarea,
/// xmp), forgivingly: a `<` that starts no tag is text, and the file may end anywhere.
struct CHMScanner {
    enum Token {
        case text(Range<Int>)
        case start(CHMTag)
        case end(String)
        /// The content of a raw text element, whose start tag came just before.
        case raw(String, Range<Int>)
    }

    let bytes: [UInt8]
    private var at = 0
    private var pendingRaw: String?

    static let rawElements: Set<String> = ["script", "style", "title", "textarea", "xmp"]

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func next() -> Token? {
        let count = bytes.count
        if let raw = pendingRaw {
            pendingRaw = nil
            let start = at
            let end = findClosing(raw, from: at) ?? count
            at = end
            // Step over the closing tag, too.
            if at < count, let close = index(of: 0x3E, from: at) { at = close + 1 } else { at = count }
            return .raw(raw, start..<end)
        }
        while at < count {
            if bytes[at] != 0x3C {
                let start = at
                at = nextTagStart(from: at + 1)
                return .text(start..<at)
            }
            // "<" at `at`.
            let following = at + 1 < count ? bytes[at + 1] : 0
            if following == 0x21 {
                if at + 3 < count, bytes[at + 2] == 0x2D, bytes[at + 3] == 0x2D {
                    at = findCommentEnd(from: at + 4)
                } else {
                    at = (index(of: 0x3E, from: at) ?? (count - 1)) + 1
                }
                continue
            }
            if following == 0x3F {
                at = (index(of: 0x3E, from: at) ?? (count - 1)) + 1
                continue
            }
            if following == 0x2F, at + 2 < count, Self.isLetter(bytes[at + 2]) {
                var cursor = at + 2
                let name = readName(&cursor)
                at = (index(of: 0x3E, from: cursor) ?? (count - 1)) + 1
                return .end(name)
            }
            if Self.isLetter(following) {
                var cursor = at + 1
                let name = readName(&cursor)
                var tag = CHMTag(name: name, attributes: [], selfClosing: false)
                readAttributes(&cursor, into: &tag)
                at = cursor
                if Self.rawElements.contains(name), !tag.selfClosing { pendingRaw = name }
                return .start(tag)
            }
            // A "<" that starts nothing is text.
            let start = at
            at = nextTagStart(from: at + 1)
            return .text(start..<at)
        }
        return nil
    }

    private func index(of byte: UInt8, from start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if bytes[index] == byte { return index }
            index += 1
        }
        return nil
    }

    private func nextTagStart(from start: Int) -> Int {
        index(of: 0x3C, from: start) ?? bytes.count
    }

    private func findCommentEnd(from start: Int) -> Int {
        var index = start
        while index + 2 < bytes.count {
            if bytes[index] == 0x2D, bytes[index + 1] == 0x2D, bytes[index + 2] == 0x3E { return index + 3 }
            index += 1
        }
        // An unclosed comment: HTML would hide the rest, but a stray "<!--" is more likely a mistake, so
        // only up to the next ">" goes.
        return (self.index(of: 0x3E, from: start) ?? (bytes.count - 1)) + 1
    }

    /// Where `</name` starts, in any case.
    private func findClosing(_ name: String, from start: Int) -> Int? {
        let wanted = Array(name.utf8)
        var index = start
        while let open = self.index(of: 0x3C, from: index) {
            if open + 1 + wanted.count < bytes.count, bytes[open + 1] == 0x2F {
                var matches = true
                for (offset, byte) in wanted.enumerated() where Self.lower(bytes[open + 2 + offset]) != byte {
                    matches = false
                    break
                }
                if matches {
                    let after = open + 2 + wanted.count
                    if after >= bytes.count || !Self.isNameByte(bytes[after]) { return open }
                }
            }
            index = open + 1
        }
        return nil
    }

    private func readName(_ cursor: inout Int) -> String {
        let start = cursor
        while cursor < bytes.count, Self.isNameByte(bytes[cursor]) || bytes[cursor] == 0x3A { cursor += 1 }
        return String(decoding: bytes[start..<cursor].map(Self.lower), as: UTF8.self)
    }

    /// Reads attributes up to and over the closing ">", which a quoted value may hide.
    private func readAttributes(_ cursor: inout Int, into tag: inout CHMTag) {
        let count = bytes.count
        while cursor < count {
            let byte = bytes[cursor]
            if byte == 0x3E { cursor += 1; return }
            if byte == 0x2F {
                if cursor + 1 < count, bytes[cursor + 1] == 0x3E { tag.selfClosing = true; cursor += 2; return }
                cursor += 1
                continue
            }
            if Self.isSpace(byte) || byte == 0x22 || byte == 0x27 || byte == 0x3D { cursor += 1; continue }
            if byte == 0x3C { return }  // A tag never closed; the next one starts here.
            let start = cursor
            while cursor < count, !Self.isSpace(bytes[cursor]), bytes[cursor] != 0x3D, bytes[cursor] != 0x3E,
                  !(bytes[cursor] == 0x2F && cursor + 1 < count && bytes[cursor + 1] == 0x3E) {
                cursor += 1
            }
            let name = String(decoding: bytes[start..<cursor].map(Self.lower), as: UTF8.self)
            var probe = cursor
            while probe < count, Self.isSpace(bytes[probe]) { probe += 1 }
            var value = name
            if probe < count, bytes[probe] == 0x3D {
                probe += 1
                while probe < count, Self.isSpace(bytes[probe]) { probe += 1 }
                if probe < count, bytes[probe] == 0x22 || bytes[probe] == 0x27 {
                    let quote = bytes[probe]
                    let valueStart = probe + 1
                    var end = valueStart
                    while end < count, bytes[end] != quote { end += 1 }
                    value = Self.decodeText(bytes[valueStart..<end])
                    cursor = min(end + 1, count)
                } else {
                    let valueStart = probe
                    var end = valueStart
                    while end < count, !Self.isSpace(bytes[end]), bytes[end] != 0x3E { end += 1 }
                    value = Self.decodeText(bytes[valueStart..<end])
                    cursor = end
                }
            } else {
                cursor = probe
            }
            if !name.isEmpty, !tag.attributes.contains(where: { $0.name == name }) { tag.attributes.append((name, value)) }
        }
    }

    // MARK: Characters

    static func lower(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }
    static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A }
    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    static func isNameByte(_ byte: UInt8) -> Bool { isLetter(byte) || isDigit(byte) || byte == 0x2D || byte == 0x5F || byte == 0x2E }
    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C }

    /// Text with its character references decoded.
    static func decodeText(_ bytes: ArraySlice<UInt8>) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        appendDecoded(bytes, to: &output, escaping: false)
        return String(decoding: output, as: UTF8.self)
    }

    private static let builtIn: [String: UInt8] = ["amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22, "apos": 0x27]

    /// Appends text with references decoded and characters XML does not allow dropped. With `escaping`, the
    /// result is escaped for XML text and attribute values.
    static func appendDecoded(_ bytes: ArraySlice<UInt8>, to output: inout [UInt8], escaping: Bool) {
        var index = bytes.startIndex
        let end = bytes.endIndex
        func put(_ byte: UInt8) {
            guard escaping else { output.append(byte); return }
            switch byte {
            case 0x26: output.append(contentsOf: [0x26, 0x61, 0x6D, 0x70, 0x3B])
            case 0x3C: output.append(contentsOf: [0x26, 0x6C, 0x74, 0x3B])
            case 0x3E: output.append(contentsOf: [0x26, 0x67, 0x74, 0x3B])
            case 0x22: output.append(contentsOf: [0x26, 0x71, 0x75, 0x6F, 0x74, 0x3B])
            default: output.append(byte)
            }
        }
        func put(scalar value: UInt32) {
            guard value >= 0x20 || value == 0x09 || value == 0x0A || value == 0x0D, value != 0xFFFE, value != 0xFFFF,
                  let scalar = Unicode.Scalar(value) else { return }
            if value < 0x80 { put(UInt8(value)); return }
            output.append(contentsOf: String(Character(scalar)).utf8)
        }
        while index < end {
            let byte = bytes[index]
            if byte != 0x26 {
                if byte < 0x20, byte != 0x09, byte != 0x0A, byte != 0x0D {
                    index += 1
                    continue
                }
                put(byte)
                index += 1
                continue
            }
            // "&": a reference, or a plain ampersand.
            var cursor = index + 1
            if cursor < end, bytes[cursor] == 0x23 {
                cursor += 1
                let hex = cursor < end && (bytes[cursor] | 0x20) == 0x78
                if hex { cursor += 1 }
                let digitsStart = cursor
                var value: UInt32 = 0
                while cursor < end, cursor - digitsStart < 8 {
                    let digit = bytes[cursor]
                    if isDigit(digit) {
                        value = value * (hex ? 16 : 10) + UInt32(digit - 0x30)
                    } else if hex, (digit | 0x20) >= 0x61, (digit | 0x20) <= 0x66 {
                        value = value * 16 + UInt32((digit | 0x20) - 0x61 + 10)
                    } else {
                        break
                    }
                    cursor += 1
                }
                if cursor > digitsStart {
                    if cursor < end, bytes[cursor] == 0x3B { cursor += 1 }
                    value = FormatSupport.windows1252Scalar(value)
                    if value == 0 || (0xD800...0xDFFF).contains(value) || value > 0x10FFFF { value = 0xFFFD }
                    put(scalar: value)
                    index = cursor
                    continue
                }
                put(0x26)
                index += 1
                continue
            }
            let nameStart = cursor
            while cursor < end, cursor - nameStart < 32, isLetter(bytes[cursor]) || isDigit(bytes[cursor]) { cursor += 1 }
            if cursor > nameStart {
                let name = String(decoding: bytes[nameStart..<cursor], as: UTF8.self)
                let closed = cursor < end && bytes[cursor] == 0x3B
                if let ascii = builtIn[name] ?? builtIn[name.lowercased()] {
                    put(ascii)
                    index = closed ? cursor + 1 : cursor
                    continue
                }
                if let character = HTMLEntities.table[name] {
                    for scalar in character.unicodeScalars { put(scalar: scalar.value) }
                    index = closed ? cursor + 1 : cursor
                    continue
                }
            }
            put(0x26)
            index += 1
        }
    }
}

// MARK: - Page writer

/// Lays the tokens of a page out again as XHTML, closing what HTML leaves open.
struct CHMPageWriter {
    private var head: [UInt8] = []
    private var body: [UInt8] = []
    private var stack: [String] = []
    /// Inside an element left out with all it holds; counts nested ones of the same name.
    private var dropping: (name: String, depth: Int)?

    private static let voids: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
        "basefont", "bgsound", "frame", "isindex", "keygen", "spacer", "image",
    ]
    /// Left out with everything in them.
    private static let dropped: Set<String> = ["iframe", "select", "map", "noembed", "template", "svg", "math"]
    /// Left out, what they hold kept. The content of an `<object>` is what shows when the object cannot, and the
    /// help viewer's own controls hold only `<param>`s.
    private static let unwrapped: Set<String> = ["html", "head", "body", "form", "noscript", "nobr", "label", "button", "fieldset",
                                                 "legend", "frame", "frameset", "noframes", "object", "applet", "param", "embed"]
    private static let closesParagraph: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl", "dd", "dt", "figcaption",
        "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "menu", "nav", "ol", "p", "pre",
        "section", "table", "ul", "listing", "xmp", "plaintext",
    ]
    private static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    /// Elements a closing tag or an implied end does not reach past.
    private static let scopes: Set<String> = ["table", "td", "th", "caption"]

    mutating func take(_ token: CHMScanner.Token, _ bytes: [UInt8]) {
        if let drop = dropping {
            switch token {
            case .start(let tag) where tag.name == drop.name && !tag.selfClosing:
                dropping?.depth += 1
            case .end(let name) where name == drop.name:
                dropping = drop.depth > 1 ? (drop.name, drop.depth - 1) : nil
            default:
                break
            }
            return
        }
        switch token {
        case .text(let range):
            CHMScanner.appendDecoded(bytes[range], to: &body, escaping: true)
        case .raw(let name, let range):
            if name == "style" {
                // As CDATA, so the selectors' ">" and the quotes stay as they are.
                head.append(contentsOf: Array("<style><![CDATA[".utf8))
                let css = String(decoding: bytes[range], as: UTF8.self).replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>")
                head.append(contentsOf: Array(css.utf8))
                head.append(contentsOf: Array("]]></style>".utf8))
            } else if name == "xmp" {
                body.append(contentsOf: Array("<pre>".utf8))
                for byte in bytes[range] { appendEscaped(byte) }
                body.append(contentsOf: Array("</pre>".utf8))
            }
            // Scripts, titles and text areas are not text of the page.
        case .start(let tag):
            start(tag)
        case .end(let name):
            end(name)
        }
    }

    private mutating func appendEscaped(_ byte: UInt8) {
        switch byte {
        case 0x26: body.append(contentsOf: Array("&amp;".utf8))
        case 0x3C: body.append(contentsOf: Array("&lt;".utf8))
        case 0x3E: body.append(contentsOf: Array("&gt;".utf8))
        default: if byte >= 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { body.append(byte) }
        }
    }

    private mutating func start(_ tag: CHMTag) {
        let name = tag.name
        // Namespaced tags of Word and the like: only their content.
        if name.contains(":") || Self.unwrapped.contains(name) { return }
        if Self.dropped.contains(name) {
            if !tag.selfClosing { dropping = (name, 1) }
            return
        }
        switch name {
        case "style", "title", "textarea", "xmp", "script":
            // Their text comes as a raw token; a self-closed one has none.
            return
        case "meta", "base":
            return
        case "link":
            head.append(contentsOf: open(tag, empty: true))
            return
        default:
            break
        }
        if Self.closesParagraph.contains(name) { closeParagraph() }
        switch name {
        case "li": closeOpen(["li"], within: ["ul", "ol", "menu", "dir", "table", "td", "th"])
        case "dt", "dd": closeOpen(["dt", "dd"], within: ["dl", "table", "td", "th"])
        case "tr": closeOpen(["tr"], within: ["table"])
        case "td", "th": closeOpen(["td", "th"], within: ["tr", "table"])
        case "thead", "tbody", "tfoot": closeOpen(["thead", "tbody", "tfoot"], within: ["table"])
        case "a": closeOpen(["a"], within: Self.scopes)
        case "option": return
        default: break
        }
        if Self.headings.contains(name), let top = stack.last, Self.headings.contains(top) { pop(to: stack.count - 1) }
        if Self.voids.contains(name) {
            body.append(contentsOf: open(tag, empty: true))
            return
        }
        body.append(contentsOf: open(tag, empty: tag.selfClosing))
        if !tag.selfClosing { stack.append(name) }
    }

    private mutating func end(_ name: String) {
        if name == "br" {
            body.append(contentsOf: Array("<br/>".utf8))
            return
        }
        if name.contains(":") || Self.voids.contains(name) || Self.unwrapped.contains(name) { return }
        let tableTag = ["table", "tr", "td", "th", "thead", "tbody", "tfoot", "caption"].contains(name)
        var index = stack.count - 1
        while index >= 0 {
            if stack[index] == name {
                pop(to: index)
                return
            }
            // A closing tag of something outside the table cell it is written in is a mistake; it is let be.
            if !tableTag, Self.scopes.contains(stack[index]) { return }
            index -= 1
        }
    }

    /// Closes an open paragraph, unless a table cell lies between.
    private mutating func closeParagraph() {
        closeOpen(["p"], within: Self.scopes)
    }

    /// Closes the nearest open element named in `names`, with everything opened inside it, unless an element
    /// named in `within` comes first.
    private mutating func closeOpen(_ names: Set<String>, within: Set<String>) {
        var index = stack.count - 1
        while index >= 0 {
            if names.contains(stack[index]) {
                pop(to: index)
                return
            }
            if within.contains(stack[index]) { return }
            index -= 1
        }
    }

    /// Closes the open elements from the innermost down to `index`, that one included.
    private mutating func pop(to index: Int) {
        while stack.count > index {
            let name = stack.removeLast()
            body.append(contentsOf: Array("</\(name)>".utf8))
        }
    }

    /// The tag written out; attribute values were decoded when read, so they are escaped again here.
    private func open(_ tag: CHMTag, empty: Bool) -> [UInt8] {
        var output: [UInt8] = [0x3C]
        output.append(contentsOf: tag.name.utf8)
        for attribute in tag.attributes where Self.isXMLName(attribute.name) {
            output.append(0x20)
            output.append(contentsOf: attribute.name.utf8)
            output.append(contentsOf: [0x3D, 0x22])
            for byte in attribute.value.utf8 {
                switch byte {
                case 0x26: output.append(contentsOf: Array("&amp;".utf8))
                case 0x3C: output.append(contentsOf: Array("&lt;".utf8))
                case 0x22: output.append(contentsOf: Array("&quot;".utf8))
                case 0x09, 0x0A, 0x0D: output.append(0x20)
                default: if byte >= 0x20 { output.append(byte) }
                }
            }
            output.append(0x22)
        }
        if empty { output.append(0x2F) }
        output.append(0x3E)
        return output
    }

    /// A name XML takes without a namespace: a letter or "_", then letters, digits, "-", "_" and ".".
    private static func isXMLName(_ name: String) -> Bool {
        guard let first = name.utf8.first, CHMScanner.isLetter(first) || first == 0x5F, name != "xmlns" else { return false }
        return name.utf8.allSatisfy { CHMScanner.isNameByte($0) }
    }

    mutating func finish() -> Data {
        pop(to: 0)
        var output: [UInt8] = []
        output.reserveCapacity(head.count + body.count + 64)
        output.append(contentsOf: Array("<html><head>".utf8))
        output.append(contentsOf: head)
        output.append(contentsOf: Array("</head><body>".utf8))
        output.append(contentsOf: body)
        output.append(contentsOf: Array("</body></html>".utf8))
        return Data(output)
    }
}
