import Foundation
import ReaderCore

/// A web page saved with its images in one MIME file (`.mht`, `.mhtml`), as browsers and Word save it.
/// The root HTML part is read like a web page; images and stylesheets are the other parts, found by
/// `Content-Location` or `Content-ID`, and decoded only when they are shown.
public struct MHTMLBook: BookContent {
    public let metadata: BookMetadata
    public let chapters: [ChapterInfo]
    private let parts: DocumentSupport.Parts
    private let data: Data
    private let mime: [MIME.Part]
    private let inline: [String: Data]

    public init(url: URL, options: OpenOptions = OpenOptions(), context: OpenContext = OpenContext()) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe), fallbackTitle: context.stem(of: url),
                      options: options)
    }

    public init(data: Data, fallbackTitle: String, options: OpenOptions = OpenOptions()) throws {
        self.data = data
        let message = MIME.parse(data)
        let mime = message.parts
        self.mime = mime
        guard let root = message.root, mime.indices.contains(root) else { throw FormatError.unreadableText }
        let rootPart = mime[root]
        let html = DocumentSupport.decodeHTML(rootPart.body(in: data), declared: rootPart.charset, chosen: options.encoding)
        let base = rootPart.location.flatMap { URL(string: $0) }
        func find(_ reference: String) -> Int? {
            MIME.find(reference, base: base, in: mime, skipping: root)
        }
        let page = DocumentSupport.Page(text: html, resolve: { reference in
            find(reference).map { "part/\($0)" }
        }, stylesheet: { reference in
            guard let index = find(reference) else { return nil }
            let part = mime[index]
            return StyleSheet(css: DocumentSupport.decodeHTML(part.body(in: data), declared: part.charset))
        }, link: { href in
            // A saved page's links lead back to the web, from where the page was saved; "#name" stays on the page.
            guard let target = HTMLBlocks.link(href), case .inside(let path, _) = target, !path.isEmpty else {
                return HTMLBlocks.link(href)
            }
            guard let base, let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base) else { return nil }
            return .external(url.absoluteString)
        })
        inline = page.images
        metadata = DocumentSupport.metadata(title: page.title ?? message.subject, author: page.author ?? message.from,
                                            language: page.language, cover: nil, fileName: fallbackTitle)
        parts = try DocumentSupport.parts(of: page.blocks, title: metadata.title, options: options)
        chapters = parts.chapters
    }

    public func blocks(inChapter index: Int) throws -> [Block] { try parts.blocks(index) }

    public func resource(at path: String) -> Data? {
        if let image = inline[path] { return image }
        guard path.hasPrefix("part/"), let index = Int(path.dropFirst(5)), mime.indices.contains(index) else { return nil }
        return mime[index].body(in: data)
    }
}

/// Just enough of MIME (RFC 2045–2047) to read a saved web page.
enum MIME {
    struct Part: Sendable {
        var type: String
        var charset: String?
        var encoding: String
        var location: String?
        /// Without the angle brackets.
        var contentID: String?
        /// Where the body lies in the file, still encoded.
        var range: Range<Int>

        /// The body with its transfer encoding undone.
        func body(in data: Data) -> Data {
            let raw = data.subdata(in: (data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound))
            switch encoding {
            case "base64": return Data(base64Encoded: raw, options: .ignoreUnknownCharacters) ?? Data()
            case "quoted-printable": return MIME.quotedPrintable(raw)
            default: return raw
            }
        }
    }

    struct Message {
        var parts: [Part]
        var root: Int?
        var subject: String?
        var from: String?
    }

    static func parse(_ data: Data) -> Message {
        let (headers, bodyStart) = readHeaders(data, from: 0)
        let type = parameters(headers["content-type"] ?? "text/html")
        var parts: [Part] = []
        collect(data, headers: headers, type: type, body: bodyStart..<data.count, into: &parts, depth: 0)
        var root: Int?
        if let start = type.params["start"] {
            let id = start.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            root = parts.firstIndex { $0.contentID == id }
        }
        root = root ?? parts.firstIndex { $0.type == "text/html" || $0.type == "application/xhtml+xml" }
            ?? parts.firstIndex { $0.type.hasPrefix("text/") }
        let from = headers["from"].map(decodeWords).map { value in
            // "Name <address>" gives the name.
            value.split(separator: "<").first.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? value
        }
        return Message(parts: parts, root: root, subject: headers["subject"].map(decodeWords),
                       from: from.flatMap { $0.isEmpty || $0.contains("@") || $0.lowercased().contains("saved by") ? nil : $0 })
    }

    private static func collect(_ data: Data, headers: [String: String], type: (value: String, params: [String: String]),
                                body: Range<Int>, into parts: inout [Part], depth: Int) {
        if type.value.hasPrefix("multipart/"), let boundary = type.params["boundary"], !boundary.isEmpty, depth < 8 {
            for range in split(data, in: body, boundary: boundary) {
                let (inner, start) = readHeaders(data, from: range.lowerBound, limit: range.upperBound)
                let innerType = parameters(inner["content-type"] ?? "text/plain")
                collect(data, headers: inner, type: innerType, body: start..<range.upperBound, into: &parts, depth: depth + 1)
            }
            return
        }
        let location = headers["content-location"]?.trimmingCharacters(in: .whitespaces)
        let id = headers["content-id"]?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t"))
        parts.append(Part(type: type.value, charset: type.params["charset"],
                          encoding: (headers["content-transfer-encoding"] ?? "7bit").trimmingCharacters(in: .whitespaces).lowercased(),
                          location: location?.isEmpty == false ? location : nil, contentID: id?.isEmpty == false ? id : nil,
                          range: body.lowerBound..<max(body.lowerBound, body.upperBound)))
    }

    /// The part a reference of the page names: "cid:…", a `Content-Location` as written or resolved against
    /// the page's own, or the same file name as a last resort.
    static func find(_ reference: String, base: URL?, in parts: [Part], skipping root: Int) -> Int? {
        let trimmed = reference.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("cid:") {
            let id = String(trimmed.dropFirst(4)).removingPercentEncoding ?? String(trimmed.dropFirst(4))
            return parts.firstIndex { $0.contentID == id }
        }
        if let exact = parts.indices.first(where: { $0 != root && parts[$0].location == trimmed }) { return exact }
        if let base, let resolved = URL(string: trimmed, relativeTo: base)?.absoluteString,
           let found = parts.indices.first(where: { $0 != root && parts[$0].location == resolved }) {
            return found
        }
        let name = (trimmed.split(separator: "/").last.map(String.init) ?? trimmed).lowercased()
        return parts.indices.first { index in
            index != root && parts[index].location.map { ($0.split(separator: "/").last.map(String.init) ?? $0).lowercased() == name } == true
        }
    }

    // MARK: Headers

    /// Reads header lines from `start` up to the empty line; returns them by lower-cased name, unfolded, and
    /// where the body begins.
    static func readHeaders(_ data: Data, from start: Int, limit: Int? = nil) -> ([String: String], Int) {
        let end = limit ?? data.count
        var headers: [String: String] = [:]
        var index = start
        var lastName: String?
        while index < end {
            var lineEnd = index
            while lineEnd < end, data[data.startIndex + lineEnd] != 0x0A { lineEnd += 1 }
            var line = data.subdata(in: (data.startIndex + index)..<(data.startIndex + lineEnd))
            if line.last == 0x0D { line.removeLast() }
            index = min(end, lineEnd + 1)
            if line.isEmpty { return (headers, index) }
            let text = String(decoding: line, as: UTF8.self)
            if let first = text.first, first == " " || first == "\t", let name = lastName {
                headers[name, default: ""] += " " + text.trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let colon = text.firstIndex(of: ":") else {
                // Not a header at all: there are none, and the body starts here.
                if headers.isEmpty { return ([:], start) }
                continue
            }
            let name = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if headers[name] == nil { headers[name] = value }
            lastName = name
        }
        return (headers, index)
    }

    /// "text/html; charset=utf-8; boundary="x"": the lower-cased value and its parameters.
    static func parameters(_ header: String) -> (value: String, params: [String: String]) {
        var pieces: [String] = []
        var current = ""
        var quoted = false
        for character in header {
            if character == "\"" { quoted.toggle(); continue }
            if character == ";", !quoted {
                pieces.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        pieces.append(current)
        let value = pieces.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        var params: [String: String] = [:]
        for piece in pieces.dropFirst() {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            params[key] = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        return (value, params)
    }

    /// The byte ranges of the parts between "--boundary" lines.
    static func split(_ data: Data, in range: Range<Int>, boundary: String) -> [Range<Int>] {
        let marker = Data(("--" + boundary).utf8)
        var cuts: [(start: Int, end: Int, closing: Bool)] = []
        var search = range.lowerBound
        while search < range.upperBound,
              let found = data.range(of: marker, in: (data.startIndex + search)..<(data.startIndex + range.upperBound)) {
            let at = found.lowerBound - data.startIndex
            let after = found.upperBound - data.startIndex
            search = after
            // A boundary starts a line.
            guard at == range.lowerBound || data[data.startIndex + at - 1] == 0x0A else { continue }
            let closing = after + 1 < range.upperBound && data[data.startIndex + after] == 0x2D && data[data.startIndex + after + 1] == 0x2D
            var lineEnd = after
            while lineEnd < range.upperBound, data[data.startIndex + lineEnd] != 0x0A { lineEnd += 1 }
            cuts.append((at, min(range.upperBound, lineEnd + 1), closing))
            if closing { break }
        }
        var parts: [Range<Int>] = []
        for (index, cut) in cuts.enumerated() where !cut.closing {
            var end = index + 1 < cuts.count ? cuts[index + 1].start : range.upperBound
            // The line break before the next boundary belongs to the boundary.
            if end > cut.end, data[data.startIndex + end - 1] == 0x0A { end -= 1 }
            if end > cut.end, data[data.startIndex + end - 1] == 0x0D { end -= 1 }
            if end > cut.end { parts.append(cut.end..<end) }
        }
        return parts
    }

    // MARK: Encodings

    static func quotedPrintable(_ data: Data) -> Data {
        var output = [UInt8]()
        output.reserveCapacity(data.count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            let count = bytes.count
            while index < count {
                let byte = bytes[index]
                guard byte == 0x3D else { output.append(byte); index += 1; continue }
                // "=" at the end of a line is a soft break.
                if index + 1 < count, bytes[index + 1] == 0x0A { index += 2; continue }
                if index + 2 < count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A { index += 3; continue }
                if index + 2 < count, let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                    output.append(high << 4 | low)
                    index += 3
                    continue
                }
                output.append(byte)
                index += 1
            }
        }
        return Data(output)
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    nonisolated(unsafe) private static let encodedWordPattern = /=\?([^?]+)\?([bBqQ])\?([^?]*)\?=/

    /// Decodes RFC 2047 encoded words in a header: "=?utf-8?B?…?=" and "=?koi8-r?Q?…?=".
    static func decodeWords(_ header: String) -> String {
        guard header.contains("=?") else { return header }
        var result = ""
        var rest = header[...]
        var lastWasWord = false
        while let match = rest.firstMatch(of: encodedWordPattern) {
            let between = rest[rest.startIndex..<match.range.lowerBound]
            // Space between two encoded words is not text.
            if !(lastWasWord && between.allSatisfy(\.isWhitespace)) { result += between }
            let charset = String(match.1).split(separator: "*").first.map(String.init) ?? String(match.1)
            let encoding = DocumentSupport.encoding(named: charset) ?? .utf8
            let payload = String(match.3)
            let bytes: Data?
            if match.2.lowercased() == "b" {
                bytes = Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
            } else {
                bytes = quotedPrintable(Data(payload.replacingOccurrences(of: "_", with: " ").utf8))
            }
            if let bytes, let text = String(data: bytes, encoding: encoding) { result += text } else { result += match.0 }
            rest = rest[match.range.upperBound...]
            lastWasWord = true
        }
        result += rest
        return result
    }
}
