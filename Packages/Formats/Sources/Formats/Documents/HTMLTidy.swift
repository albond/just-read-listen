import Foundation

extension DocumentSupport {
    /// Turns loosely written HTML into well-formed XHTML that `HTMLBlocks` reads with an XML parser.
    enum Tidy {
        struct Result {
            var xhtml: Data
            /// The text of the page's `<title>`, if it has one.
            var title: String?
            /// `<meta name="author">` and the like, by lower-cased name.
            var meta: [String: String]
        }

        static func xhtml(from text: String) -> Result {
            var source = text
            return source.withUTF8 { bytes in
                var cleaner = Cleaner(bytes)
                return cleaner.run()
            }
        }

        static let voidTags: Set<String> = ["area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr",
                                            "img", "input", "keygen", "link", "meta", "param", "source", "track", "wbr", "image"]
        /// Elements whose start closes an open `<p>`.
        static let closesParagraph: Set<String> = ["address", "article", "aside", "blockquote", "center", "details", "dialog",
                                                   "dir", "div", "dl", "fieldset", "figcaption", "figure", "footer", "form",
                                                   "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "main",
                                                   "menu", "nav", "ol", "p", "pre", "section", "table", "ul", "li", "dd", "dt"]
        static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
        /// Elements past which an implied close does not reach.
        static let scopes: Set<String> = ["table", "td", "th", "caption", "html", "body", "blockquote", "div", "section",
                                          "article", "aside", "ul", "ol", "dl", "li", "dd", "dt"]
        /// Whose content is text, not markup.
        static let rawText: Set<String> = ["script", "style", "title", "textarea", "xmp", "noscript", "noembed", "noframes", "template"]

        private struct Cleaner {
            let bytes: UnsafeBufferPointer<UInt8>
            var out: [UInt8] = []
            var stack: [String] = []
            var title: String?
            var meta: [String: String] = [:]
            var bodyAttributes: [UInt8] = []
            /// The language and direction the page's `<html>` gives the whole page.
            var rootAttributes: [UInt8] = []

            init(_ bytes: UnsafeBufferPointer<UInt8>) {
                self.bytes = bytes
                out.reserveCapacity(bytes.count + bytes.count / 8 + 64)
            }

            mutating func run() -> Result {
                let count = bytes.count
                var index = 0
                var textStart = 0
                while index < count {
                    guard bytes[index] == 0x3C else { index += 1; continue }
                    // Text before the tag.
                    if textStart < index { appendText(textStart, index) }
                    if let next = markup(at: index) {
                        index = next
                    } else {
                        // A "<" that starts no tag is text.
                        out.append(contentsOf: Array("&lt;".utf8))
                        index += 1
                    }
                    textStart = index
                }
                if textStart < count { appendText(textStart, count) }
                while let open = stack.popLast() { closeTag(open) }
                var document = Array(#"<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml""#.utf8)
                document.append(contentsOf: rootAttributes)
                document.append(contentsOf: Array("><body".utf8))
                document.append(contentsOf: bodyAttributes)
                document.append(0x3E)
                document.append(contentsOf: out)
                document.append(contentsOf: Array("</body></html>".utf8))
                return Result(xhtml: Data(document), title: title, meta: meta)
            }

            // MARK: Tags

            /// Reads the markup that starts at `start` ("<"); returns where it ends, or nil when it is not markup.
            mutating func markup(at start: Int) -> Int? {
                let count = bytes.count
                guard start + 1 < count else { return nil }
                let next = bytes[start + 1]
                if next == 0x21 { // "<!"
                    if matches(start, "<!--") {
                        return find("-->", from: start + 4).map { $0 + 3 } ?? count
                    }
                    if matches(start, "<![CDATA[") {
                        let end = find("]]>", from: start + 9) ?? count
                        appendEscaped(start + 9, end)
                        return min(count, end + 3)
                    }
                    return (find(">", from: start) ?? count - 1) + 1
                }
                if next == 0x3F { // "<?"
                    return (find(">", from: start) ?? count - 1) + 1
                }
                if next == 0x2F { // "</"
                    var index = start + 2
                    let nameStart = index
                    while index < count, isNameByte(bytes[index]) { index += 1 }
                    guard index > nameStart, isLetter(bytes[nameStart]) else {
                        // "</ " or "</>": a bogus comment in HTML; dropped up to ">".
                        return (find(">", from: start) ?? count - 1) + 1
                    }
                    let name = lowerName(nameStart, index)
                    let end = (find(">", from: index) ?? count - 1) + 1
                    endTag(name)
                    return end
                }
                guard isLetter(next) else { return nil }
                var index = start + 1
                while index < count, isNameByte(bytes[index]) { index += 1 }
                let name = lowerName(start + 1, index)
                var attributes: [(name: String, value: String)] = []
                var selfClosing = false
                // Attributes up to ">".
                while index < count {
                    let byte = bytes[index]
                    if byte == 0x3E { index += 1; break }
                    if isSpace(byte) { index += 1; continue }
                    if byte == 0x2F {
                        if index + 1 < count, bytes[index + 1] == 0x3E { selfClosing = true; index += 2; break }
                        index += 1
                        continue
                    }
                    let nameStart = index
                    while index < count, !isSpace(bytes[index]), bytes[index] != 0x3D, bytes[index] != 0x3E,
                          !(bytes[index] == 0x2F && index + 1 < count && bytes[index + 1] == 0x3E) {
                        index += 1
                    }
                    let attributeName = lowerName(nameStart, index)
                    while index < count, isSpace(bytes[index]) { index += 1 }
                    var value = ""
                    if index < count, bytes[index] == 0x3D {
                        index += 1
                        while index < count, isSpace(bytes[index]) { index += 1 }
                        if index < count, bytes[index] == 0x22 || bytes[index] == 0x27 {
                            let quote = bytes[index]
                            let valueStart = index + 1
                            index = valueStart
                            while index < count, bytes[index] != quote { index += 1 }
                            value = string(valueStart, index)
                            if index < count { index += 1 }
                        } else {
                            let valueStart = index
                            while index < count, !isSpace(bytes[index]), bytes[index] != 0x3E { index += 1 }
                            value = string(valueStart, index)
                        }
                    }
                    if !attributeName.isEmpty { attributes.append((attributeName, value)) }
                }
                startTag(name, attributes: attributes, selfClosing: selfClosing)
                if Tidy.rawText.contains(name), !selfClosing {
                    // The content runs to the matching end tag, whatever it holds.
                    let close = findEndTag(name, from: index) ?? count
                    let content = string(index, close)
                    switch name {
                    case "style":
                        out.append(contentsOf: Array(DocumentSupport.escapeXML(content).utf8))
                        closeOpen("style")
                    case "title":
                        let clean = HTMLEntitiesText.decode(content).trimmingCharacters(in: .whitespacesAndNewlines)
                        if title == nil, !clean.isEmpty { title = clean }
                    case "textarea", "xmp":
                        out.append(contentsOf: Array(DocumentSupport.escapeXML(content).utf8))
                        closeOpen(name)
                    default:
                        break
                    }
                    guard close < count else { return count }
                    return (find(">", from: close) ?? count - 1) + 1
                }
                return index
            }

            mutating func startTag(_ raw: String, attributes: [(name: String, value: String)], selfClosing: Bool) {
                var name = raw
                switch name {
                case "html":
                    if let lang = attributes.first(where: { $0.name == "lang" || $0.name == "xml:lang" })?.value, !lang.isEmpty {
                        meta["lang"] = lang
                    }
                    if rootAttributes.isEmpty {
                        let kept = attributes.filter { ["lang", "xml:lang", "dir"].contains($0.name) }
                        rootAttributes = Array(attributeText(kept).utf8)
                    }
                    return
                case "head":
                    return
                case "body":
                    if bodyAttributes.isEmpty { bodyAttributes = Array(attributeText(attributes).utf8) }
                    return
                case "meta":
                    if let key = attributes.first(where: { $0.name == "name" || $0.name == "property" })?.value.lowercased(),
                       let content = attributes.first(where: { $0.name == "content" })?.value {
                        meta[key] = HTMLEntitiesText.decode(content)
                    }
                    return
                case "title", "script", "noscript", "template", "noembed", "noframes":
                    return
                default:
                    break
                }
                if name.contains(":") {
                    // Word and Office write elements such as <o:p>; without their namespaces they are kept as
                    // plain inline elements of their own name.
                    name = name.replacingOccurrences(of: ":", with: "-")
                }
                guard isValidName(name) else { return }
                impliedCloses(before: name)
                out.append(0x3C)
                out.append(contentsOf: Array(name.utf8))
                out.append(contentsOf: Array(attributeText(attributes).utf8))
                if Tidy.voidTags.contains(name) || (selfClosing && !Tidy.rawText.contains(name)) {
                    out.append(contentsOf: [0x2F, 0x3E])
                    return
                }
                out.append(0x3E)
                stack.append(name)
            }

            /// Closes what HTML closes by itself when `name` starts.
            mutating func impliedCloses(before name: String) {
                if Tidy.closesParagraph.contains(name) { closeInScope("p") }
                switch name {
                case "li": closeInScope("li", stopAt: ["ul", "ol", "menu", "dir"])
                case "dt", "dd":
                    closeInScope("dt", stopAt: ["dl"])
                    closeInScope("dd", stopAt: ["dl"])
                case "tr":
                    closeInScope("td", stopAt: ["table", "tr"])
                    closeInScope("th", stopAt: ["table", "tr"])
                    closeInScope("tr", stopAt: ["table"])
                case "td", "th":
                    closeInScope("td", stopAt: ["table", "tr"])
                    closeInScope("th", stopAt: ["table", "tr"])
                case "thead", "tbody", "tfoot":
                    for open in ["td", "th", "tr", "thead", "tbody", "tfoot"] { closeInScope(open, stopAt: ["table"]) }
                case "option":
                    closeInScope("option", stopAt: ["select"])
                default:
                    break
                }
                if Tidy.headings.contains(name), let last = stack.last, Tidy.headings.contains(last) { closeOpen(last) }
            }

            /// Closes `name` and what is open inside it, when it is open and not shut away behind a scope element.
            mutating func closeInScope(_ name: String, stopAt: Set<String> = Tidy.scopes) {
                guard let at = stack.lastIndex(of: name) else { return }
                if stack[(at + 1)...].contains(where: { stopAt.contains($0) && $0 != name }) { return }
                while stack.count > at { closeTag(stack.removeLast()) }
            }

            mutating func closeOpen(_ name: String) {
                guard let at = stack.lastIndex(of: name) else { return }
                while stack.count > at { closeTag(stack.removeLast()) }
            }

            mutating func endTag(_ raw: String) {
                var name = raw
                if name.contains(":") { name = name.replacingOccurrences(of: ":", with: "-") }
                switch name {
                case "html", "head", "body": return
                case "br":
                    // "</br>" is read as "<br>".
                    out.append(contentsOf: Array("<br/>".utf8))
                    return
                case "p" where !stack.contains("p"):
                    // "</p>" alone makes an empty paragraph, which says nothing here.
                    return
                default:
                    break
                }
                guard let at = stack.lastIndex(of: name) else { return }
                // A list item or a cell ends at its list or table, not at a stray close inside.
                while stack.count > at { closeTag(stack.removeLast()) }
            }

            mutating func closeTag(_ name: String) {
                out.append(contentsOf: [0x3C, 0x2F])
                out.append(contentsOf: Array(name.utf8))
                out.append(0x3E)
            }

            func attributeText(_ attributes: [(name: String, value: String)]) -> String {
                var seen: Set<String> = []
                var text = ""
                for (rawName, value) in attributes {
                    var name = rawName
                    // Namespaced attributes lose their prefix, except the one XML itself knows.
                    if name.hasPrefix("xlink:") { name = String(name.dropFirst(6)) }
                    if name.hasPrefix("xmlns") { continue }
                    if name.contains(":"), !name.hasPrefix("xml:") { name = name.replacingOccurrences(of: ":", with: "-") }
                    guard isValidName(name), seen.insert(name).inserted else { continue }
                    text += " \(name)=\"\(Self.escapeAttribute(value))\""
                }
                return text
            }

            /// Keeps references XML can read, escapes everything else.
            static func escapeAttribute(_ value: String) -> String {
                var result = ""
                var index = value.startIndex
                while index < value.endIndex {
                    let character = value[index]
                    switch character {
                    case "&":
                        if let end = HTMLEntitiesText.referenceEnd(in: value, at: index) {
                            result += value[index..<end]
                            index = end
                            continue
                        }
                        result += "&amp;"
                    case "<": result += "&lt;"
                    case "\"": result += "&quot;"
                    default:
                        for scalar in character.unicodeScalars where DocumentSupport.isXMLCharacter(scalar.value) {
                            result.unicodeScalars.append(scalar == "\n" || scalar == "\r" || scalar == "\t" ? " " : scalar)
                        }
                    }
                    index = value.index(after: index)
                }
                return result
            }

            // MARK: Text

            /// Copies text, escaping a bare "&" and ">" and dropping characters XML does not allow.
            mutating func appendText(_ start: Int, _ end: Int) {
                var index = start
                while index < end {
                    let byte = bytes[index]
                    switch byte {
                    case 0x26:
                        if let length = referenceLength(at: index, end: end) {
                            out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[index..<(index + length)]))
                            index += length
                            continue
                        }
                        out.append(contentsOf: Array("&amp;".utf8))
                    case 0x3E: out.append(contentsOf: Array("&gt;".utf8))
                    case 0x09, 0x0A, 0x0D: out.append(byte)
                    case 0..<0x20: break
                    default: out.append(byte)
                    }
                    index += 1
                }
            }

            mutating func appendEscaped(_ start: Int, _ end: Int) {
                guard start < end else { return }
                out.append(contentsOf: Array(DocumentSupport.escapeXML(string(start, end)).utf8))
            }

            /// The length of a character reference XML accepts ("&amp;", "&#169;", "&nbsp;" for the entity table)
            /// starting at `index`, or nil for a bare ampersand.
            func referenceLength(at index: Int, end: Int) -> Int? {
                var cursor = index + 1
                guard cursor < end else { return nil }
                if bytes[cursor] == 0x23 {
                    cursor += 1
                    let hex = cursor < end && (bytes[cursor] | 0x20) == 0x78
                    if hex { cursor += 1 }
                    let digitsStart = cursor
                    var value: UInt32 = 0
                    while cursor < end, cursor - digitsStart < 8 {
                        let byte = bytes[cursor]
                        if let digit = Self.digit(byte, hex: hex) {
                            value = value * (hex ? 16 : 10) + digit
                            cursor += 1
                        } else { break }
                    }
                    guard cursor > digitsStart, cursor < end, bytes[cursor] == 0x3B,
                          DocumentSupport.isXMLCharacter(value) else { return nil }
                    return cursor + 1 - index
                }
                let nameStart = cursor
                while cursor < end, cursor - nameStart < 32, isAlphanumeric(bytes[cursor]) { cursor += 1 }
                guard cursor > nameStart, cursor < end, bytes[cursor] == 0x3B else { return nil }
                return cursor + 1 - index
            }

            static func digit(_ byte: UInt8, hex: Bool) -> UInt32? {
                switch byte {
                case 0x30...0x39: UInt32(byte - 0x30)
                case 0x61...0x66 where hex: UInt32(byte - 0x61 + 10)
                case 0x41...0x46 where hex: UInt32(byte - 0x41 + 10)
                default: nil
                }
            }

            // MARK: Bytes

            func matches(_ start: Int, _ literal: StaticString) -> Bool {
                let length = literal.utf8CodeUnitCount
                guard start + length <= bytes.count else { return false }
                let pointer = literal.utf8Start
                for offset in 0..<length {
                    // Letters are compared without regard to case.
                    let fold: UInt8 = isLetter(pointer[offset]) ? 0x20 : 0
                    if bytes[start + offset] | fold != pointer[offset] | fold { return false }
                }
                return true
            }

            func find(_ literal: StaticString, from start: Int) -> Int? {
                let length = literal.utf8CodeUnitCount
                let pointer = literal.utf8Start
                guard length > 0, bytes.count >= length else { return nil }
                var index = max(0, start)
                let first = pointer[0]
                while index + length <= bytes.count {
                    if bytes[index] == first {
                        var same = true
                        for offset in 1..<max(1, length) where bytes[index + offset] != pointer[offset] { same = false; break }
                        if same { return index }
                    }
                    index += 1
                }
                return nil
            }

            /// Where "</name" starts, compared without regard to case.
            func findEndTag(_ name: String, from start: Int) -> Int? {
                let target = Array(name.utf8)
                var index = start
                while index + 2 + target.count <= bytes.count {
                    if bytes[index] == 0x3C, bytes[index + 1] == 0x2F {
                        var same = true
                        for (offset, byte) in target.enumerated() where (bytes[index + 2 + offset] | 0x20) != byte {
                            same = false
                            break
                        }
                        if same {
                            let after = index + 2 + target.count
                            if after >= bytes.count || !isNameByte(bytes[after]) { return index }
                        }
                    }
                    index += 1
                }
                return nil
            }

            func string(_ start: Int, _ end: Int) -> String {
                guard start < end else { return "" }
                return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
            }

            func lowerName(_ start: Int, _ end: Int) -> String {
                guard start < end else { return "" }
                var name = [UInt8]()
                name.reserveCapacity(end - start)
                for index in start..<end {
                    let byte = bytes[index]
                    name.append(byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte)
                }
                return String(decoding: name, as: UTF8.self)
            }

            func isValidName(_ name: String) -> Bool {
                guard let first = name.utf8.first, isLetter(first) || first == 0x5F else { return false }
                return name.utf8.allSatisfy { isAlphanumeric($0) || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E || $0 == 0x3A }
                    && name.utf8.filter { $0 == 0x3A }.count <= 1
            }

            func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C }
            func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A }
            func isAlphanumeric(_ byte: UInt8) -> Bool { isLetter(byte) || (byte >= 0x30 && byte <= 0x39) }
            func isNameByte(_ byte: UInt8) -> Bool { isAlphanumeric(byte) || byte == 0x2D || byte == 0x5F || byte == 0x3A || byte == 0x2E }
        }
    }

    /// Character references in text that is read here directly, not by an XML parser.
    enum HTMLEntitiesText {
        static func decode(_ text: String) -> String {
            HTMLEntities.decode(text)
        }

        static func referenceEnd(in text: String, at index: String.Index) -> String.Index? {
            HTMLEntities.referenceEnd(in: text, at: index)
        }
    }
}
