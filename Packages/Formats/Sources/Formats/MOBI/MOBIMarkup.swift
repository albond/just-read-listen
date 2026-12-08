import Foundation

/// Turns the HTML a Mobipocket or Kindle book holds into well-formed XHTML for `HTMLBlocks`.
enum MOBIMarkup {
    /// Deeper nesting than this is broken markup (thousands of unclosed tags); the XML parser would give up.
    static let maxDepth = 160

    private static let voids: Set<String> = [
        "br", "hr", "img", "image", "meta", "link", "input", "col", "area", "base", "wbr", "param", "source", "embed",
        "basefont", "frame", "keygen", "track", "reference", "pagebreak",
    ]
    /// Tags that are left out while what is inside them is kept.
    private static let dropped: Set<String> = ["html", "head", "body", "guide", "frameset", "section-break", "nu"]
    /// Starting one of these ends an open paragraph, as HTML does.
    private static let closesParagraph: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dir", "div", "dl", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "main", "menu", "nav", "ol", "p", "pre",
        "section", "table", "ul", "li", "dd", "dt",
    ]
    /// A paragraph or list item is not looked for past these.
    private static let scopes: Set<String> = ["td", "th", "caption", "table", "object", "ul", "ol", "dl", "blockquote", "div"]
    private static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]

    /// Old books set type with attributes, not stylesheets: `<font size="5">`, and a paragraph's space above
    /// and first-line indent as `<p height="1em" width="-14pt">`. They are written as the CSS they mean, so the
    /// book's own look comes through when the reader keeps it.
    static func presentation(_ name: String, _ attributes: [(String, String)]) -> String? {
        func value(_ key: String) -> String? {
            attributes.first { $0.0 == key }?.1.trimmingCharacters(in: .whitespaces).lowercased()
        }
        func length(_ text: String) -> String? {
            guard let number = Double(text.prefix { $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            let unit = text.drop { $0.isNumber || $0 == "." || $0 == "-" }
            guard ["", "em", "pt", "px", "%", "ex"].contains(unit) else { return nil }
            return "\(number)" + (unit.isEmpty ? "px" : String(unit))
        }
        var declarations: [String] = []
        switch name {
        case "font", "basefont":
            if let size = value("size"), !size.isEmpty {
                // HTML font sizes 1 to 7, 3 being normal; "+1" and "-1" count from 3.
                let relative = size.hasPrefix("+") || size.hasPrefix("-")
                if let number = Int(size.replacingOccurrences(of: "+", with: "")) {
                    let step = min(max(relative ? 3 + number : number, 1), 7)
                    let scales = [0.63, 0.82, 1.0, 1.13, 1.5, 2.0, 3.0]
                    declarations.append("font-size:\(scales[step - 1])em")
                }
            }
            if let face = value("face"), !face.isEmpty, !face.contains(";") { declarations.append("font-family:\(face)") }
        case "p", "div", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "li":
            if let height = value("height").flatMap(length) { declarations.append("margin-top:\(height)") }
            if let width = value("width").flatMap(length) { declarations.append("text-indent:\(width)") }
        default:
            break
        }
        return declarations.isEmpty ? nil : declarations.joined(separator: ";")
    }

    /// `bytes` are UTF-8. An `<img recindex="n">` gets the source "res/(n-1)".
    static func xhtml(_ bytes: [UInt8]) -> Data {
        var writer = Writer()
        writer.output.reserveCapacity(bytes.count + bytes.count / 8 + 64)
        writer.output.append(contentsOf: Array("<html><body>".utf8))
        bytes.withUnsafeBufferPointer { writer.run($0) }
        writer.closeAll()
        writer.output.append(contentsOf: Array("</body></html>".utf8))
        return Data(writer.output)
    }

    private struct Writer {
        var output: [UInt8] = []
        var stack: [String] = []

        mutating func run(_ input: UnsafeBufferPointer<UInt8>) {
            let end = input.count
            var index = 0
            while index < end {
                let byte = input[index]
                if byte == 0x3C, let next = tag(input, at: index) {
                    index = next
                    continue
                }
                text(byte, input, &index)
            }
        }

        // MARK: Text

        /// Copies one character of text, escaping what XML does not allow there.
        private mutating func text(_ byte: UInt8, _ input: UnsafeBufferPointer<UInt8>, _ index: inout Int) {
            switch byte {
            case 0x3C:
                output.append(contentsOf: [0x26, 0x6C, 0x74, 0x3B])
                index += 1
            case 0x3E:
                output.append(contentsOf: [0x26, 0x67, 0x74, 0x3B])
                index += 1
            case 0x26:
                index = reference(input, at: index)
            case 0x09, 0x0A, 0x0D:
                output.append(byte)
                index += 1
            case 0..<0x20:
                // Control characters are not allowed in XML; old books pad with zeros.
                index += 1
            default:
                output.append(byte)
                index += 1
            }
        }

        /// Writes a character reference so the XML parser takes it: a numeric one is checked and a number
        /// meant as Windows-1252 (as old books write dashes and quotes) is turned into its character. Named
        /// references are left for `HTMLEntities`.
        private mutating func reference(_ input: UnsafeBufferPointer<UInt8>, at start: Int) -> Int {
            guard start + 1 < input.count, input[start + 1] == 0x23 else {
                output.append(0x26)
                return start + 1
            }
            var cursor = start + 2
            var hex = false
            if cursor < input.count, input[cursor] | 0x20 == 0x78 { hex = true; cursor += 1 }
            var value: UInt32 = 0
            var digits = 0
            while cursor < input.count, digits < 8 {
                let byte = input[cursor]
                let digit: UInt32
                switch byte {
                case 0x30...0x39: digit = UInt32(byte - 0x30)
                case 0x61...0x66 where hex: digit = UInt32(byte - 0x61 + 10)
                case 0x41...0x46 where hex: digit = UInt32(byte - 0x41 + 10)
                default: digit = 99
                }
                if digit == 99 { break }
                value = value * (hex ? 16 : 10) + digit
                digits += 1
                cursor += 1
            }
            guard digits > 0 else {
                output.append(contentsOf: Array("&amp;".utf8))
                return start + 1
            }
            if cursor < input.count, input[cursor] == 0x3B { cursor += 1 }
            if value >= 0x80, value < 0xA0 {
                let character = MOBIText.windows1252(Data([UInt8(value)]))
                output.append(contentsOf: Array(character.utf8))
            } else if Self.allowed(value) {
                if let scalar = Unicode.Scalar(value) {
                    // "<" and "&" stay references so they never start markup.
                    switch value {
                    case 0x3C: output.append(contentsOf: Array("&lt;".utf8))
                    case 0x26: output.append(contentsOf: Array("&amp;".utf8))
                    default: output.append(contentsOf: Array(String(Character(scalar)).utf8))
                    }
                }
            }
            return cursor
        }

        private static func allowed(_ value: UInt32) -> Bool {
            value == 0x9 || value == 0xA || value == 0xD || (0x20...0xD7FF).contains(value) || (0xE000...0xFFFD).contains(value)
                || (0x10000...0x10FFFF).contains(value)
        }

        // MARK: Tags

        /// Reads the markup at `start` (a "<"); returns where it ends, or nil when the "<" is only text.
        private mutating func tag(_ input: UnsafeBufferPointer<UInt8>, at start: Int) -> Int? {
            let end = input.count
            guard start + 1 < end else { return nil }
            let next = input[start + 1]
            if next == 0x21 {
                if Self.matches(input, at: start, "<!--") {
                    return Self.find(input, "-->", from: start + 4).map { $0 + 3 } ?? end
                }
                if Self.matches(input, at: start, "<![CDATA[") {
                    let close = Self.find(input, "]]>", from: start + 9) ?? end
                    var index = start + 9
                    while index < close { text(input[index], input, &index) }
                    return min(close + 3, end)
                }
                return Self.find(input, ">", from: start).map { $0 + 1 } ?? end
            }
            if next == 0x3F { return Self.find(input, ">", from: start).map { $0 + 1 } ?? end }
            let closing = next == 0x2F
            let nameStart = closing ? start + 2 : start + 1
            guard nameStart < end, Self.isLetter(input[nameStart]) else { return nil }
            var cursor = nameStart
            while cursor < end, Self.isNameByte(input[cursor]) { cursor += 1 }
            let fullName = String(decoding: UnsafeBufferPointer(rebasing: input[nameStart..<cursor]), as: UTF8.self).lowercased()
            let prefix = fullName.firstIndex(of: ":").map { String(fullName[..<$0]) }
            let name = fullName.split(separator: ":").last.map(String.init) ?? fullName
            var attributes: [(String, String)] = []
            var selfClosing = false
            // Attributes up to the ">" that is not inside quotes.
            while cursor < end {
                let byte = input[cursor]
                if byte == 0x3E { cursor += 1; break }
                if byte == 0x2F, cursor + 1 < end, input[cursor + 1] == 0x3E { selfClosing = true; cursor += 2; break }
                if byte == 0x3C { break }
                if Self.isSpace(byte) || byte == 0x2F || byte == 0x22 || byte == 0x27 || byte == 0x3D { cursor += 1; continue }
                let keyStart = cursor
                while cursor < end, !Self.isSpace(input[cursor]), ![0x3D, 0x3E, 0x2F, 0x3C].contains(input[cursor]) { cursor += 1 }
                let key = String(decoding: UnsafeBufferPointer(rebasing: input[keyStart..<cursor]), as: UTF8.self).lowercased()
                while cursor < end, Self.isSpace(input[cursor]) { cursor += 1 }
                var value = ""
                if cursor < end, input[cursor] == 0x3D {
                    cursor += 1
                    while cursor < end, Self.isSpace(input[cursor]) { cursor += 1 }
                    if cursor < end, input[cursor] == 0x22 || input[cursor] == 0x27 {
                        let quote = input[cursor]
                        let valueStart = cursor + 1
                        cursor = valueStart
                        while cursor < end, input[cursor] != quote { cursor += 1 }
                        value = String(decoding: UnsafeBufferPointer(rebasing: input[valueStart..<cursor]), as: UTF8.self)
                        if cursor < end { cursor += 1 }
                    } else {
                        let valueStart = cursor
                        while cursor < end, !Self.isSpace(input[cursor]), input[cursor] != 0x3E { cursor += 1 }
                        value = String(decoding: UnsafeBufferPointer(rebasing: input[valueStart..<cursor]), as: UTF8.self)
                    }
                }
                attributes.append((key, value))
            }
            if prefix == "mbp" || MOBIMarkup.dropped.contains(name) { return cursor }
            if name == "script" || name == "style" || name == "title" {
                guard !closing else { return cursor }
                let stop = Self.findClosing(input, name, from: cursor) ?? end
                if name == "style" {
                    output.append(contentsOf: Array("<style><![CDATA[".utf8))
                    let css = String(decoding: UnsafeBufferPointer(rebasing: input[cursor..<stop]), as: UTF8.self)
                    output.append(contentsOf: Array(css.replacingOccurrences(of: "]]>", with: "]] >").utf8))
                    output.append(contentsOf: Array("]]></style>".utf8))
                }
                return Self.find(input, ">", from: stop).map { $0 + 1 } ?? end
            }
            if closing {
                close(name)
            } else {
                open(name, attributes: attributes, selfClosing: selfClosing)
            }
            return cursor
        }

        private mutating func open(_ name: String, attributes: [(String, String)], selfClosing: Bool) {
            if MOBIMarkup.closesParagraph.contains(name) { closeOpen(["p"]) }
            switch name {
            case "li": closeOpen(["li"], scopes: ["ul", "ol", "menu"])
            case "dt", "dd": closeOpen(["dt", "dd"], scopes: ["dl"])
            case "tr": closeOpen(["tr", "td", "th"], scopes: ["table", "tbody", "thead", "tfoot"])
            case "td", "th": closeOpen(["td", "th"], scopes: ["tr", "table"])
            case "option": closeOpen(["option"], scopes: ["select"])
            default: if MOBIMarkup.headings.contains(name) { closeOpen(MOBIMarkup.headings) }
            }
            let isVoid = MOBIMarkup.voids.contains(name)
            guard isVoid || stack.count < MOBIMarkup.maxDepth else { return }
            output.append(0x3C)
            output.append(contentsOf: Array(name.utf8))
            var seen: Set<String> = []
            var hasSource = false
            var recordIndex: String?
            var attributes = attributes
            if let style = MOBIMarkup.presentation(name, attributes) {
                if let existing = attributes.firstIndex(where: { $0.0 == "style" }) {
                    attributes[existing].1 = style + ";" + attributes[existing].1
                } else {
                    attributes.append(("style", style))
                }
            }
            for (rawKey, value) in attributes {
                var key = rawKey
                if key == "xlink:href" { key = "href" }
                if key == "recindex" || key == "hirecindex" || key == "lowrecindex" {
                    if recordIndex == nil || key == "recindex" { recordIndex = value }
                    continue
                }
                // Namespace declarations and prefixed attributes would need namespaces the reader does not use.
                guard Self.validName(key), !key.contains(":") || key == "xml:lang", key != "xmlns", !seen.contains(key) else { continue }
                seen.insert(key)
                if key == "src" { hasSource = true }
                write(key, value)
            }
            if !hasSource, let recordIndex, let number = Int(recordIndex.trimmingCharacters(in: .whitespaces)), number > 0 {
                write("src", "res/\(number - 1)")
            }
            if isVoid || selfClosing {
                output.append(contentsOf: [0x2F, 0x3E])
            } else {
                output.append(0x3E)
                stack.append(name)
            }
        }

        private mutating func write(_ key: String, _ value: String) {
            output.append(0x20)
            output.append(contentsOf: Array(key.utf8))
            output.append(contentsOf: [0x3D, 0x22])
            for byte in value.utf8 {
                switch byte {
                case 0x22: output.append(contentsOf: Array("&quot;".utf8))
                case 0x3C: output.append(contentsOf: Array("&lt;".utf8))
                case 0x09, 0x0A, 0x0D: output.append(0x20)
                case 0..<0x20: continue
                default: output.append(byte)
                }
            }
            output.append(0x22)
        }

        /// Closes the nearest open element named in `names`, and everything opened inside it, unless one
        /// of `scopes` comes first.
        private mutating func closeOpen(_ names: Set<String>, scopes: Set<String> = MOBIMarkup.scopes) {
            for position in stack.indices.reversed() {
                let open = stack[position]
                if names.contains(open) {
                    while stack.count > position { pop() }
                    return
                }
                if scopes.contains(open) { return }
            }
        }

        private mutating func close(_ name: String) {
            guard !MOBIMarkup.voids.contains(name), let position = stack.lastIndex(of: name) else { return }
            while stack.count > position { pop() }
        }

        private mutating func pop() {
            guard let name = stack.popLast() else { return }
            output.append(contentsOf: [0x3C, 0x2F])
            output.append(contentsOf: Array(name.utf8))
            output.append(0x3E)
        }

        mutating func closeAll() {
            while !stack.isEmpty { pop() }
        }

        // MARK: Bytes

        private static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A }

        private static func isNameByte(_ byte: UInt8) -> Bool {
            isLetter(byte) || (byte >= 0x30 && byte <= 0x39) || byte == 0x3A || byte == 0x2D || byte == 0x5F || byte == 0x2E
        }

        private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C }

        private static func validName(_ name: String) -> Bool {
            guard let first = name.utf8.first, isLetter(first) || first == 0x5F else { return false }
            return name.utf8.allSatisfy(isNameByte)
        }

        private static func matches(_ input: UnsafeBufferPointer<UInt8>, at start: Int, _ text: String) -> Bool {
            var index = start
            for byte in text.utf8 {
                guard index < input.count, input[index] | (isLetter(byte) ? 0x20 : 0) == byte | (isLetter(byte) ? 0x20 : 0) else { return false }
                index += 1
            }
            return true
        }

        static func find(_ input: UnsafeBufferPointer<UInt8>, _ text: String, from start: Int) -> Int? {
            guard let first = text.utf8.first else { return nil }
            var index = start
            while index < input.count {
                if input[index] == first, matches(input, at: index, text) { return index }
                index += 1
            }
            return nil
        }

        /// Where `</name` starts, in any case.
        private static func findClosing(_ input: UnsafeBufferPointer<UInt8>, _ name: String, from start: Int) -> Int? {
            find(input, "</" + name, from: start)
        }
    }
}
