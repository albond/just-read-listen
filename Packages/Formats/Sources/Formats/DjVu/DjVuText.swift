import CoreGraphics
import Foundation

/// The hidden text of a page (TXTa, or TXTz compressed with BZZ): the page's text in UTF-8 and a tree of zones
/// (page, column, region, paragraph, line, word, character), each a rectangle over a span of the text.
struct DjVuTextLayer: Sendable {
    enum Kind: Int, Sendable { case page = 1, column, region, paragraph, line, word, character }

    struct Zone: Sendable {
        var kind: Kind
        /// In page pixels from the lower left, as the format counts them.
        var xmin: Int, ymin: Int, xmax: Int, ymax: Int
        /// A span of the text, in UTF-8 bytes.
        var start: Int, length: Int
        var children: [Zone] = []
    }

    var text: [UInt8]
    var root: Zone?

    init(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let length = try reader.u24()
        text = try reader.take(length)
        root = nil
        guard !reader.atEnd else { return }
        _ = try reader.u8()
        var count = 0
        root = try Self.zone(&reader, textLength: length, parent: nil, previous: nil, depth: 0, count: &count)
    }

    private static func zone(_ reader: inout ByteReader, textLength: Int, parent: Zone?, previous: Zone?, depth: Int,
                             count: inout Int) throws -> Zone {
        count += 1
        guard depth < 32, count < 1_000_000 else { throw PageBookError.damaged }
        guard let kind = Kind(rawValue: try reader.u8()) else { throw PageBookError.damaged }
        var x = try reader.u16() - 0x8000
        var y = try reader.u16() - 0x8000
        let width = try reader.u16() - 0x8000
        let height = try reader.u16() - 0x8000
        var start = try reader.u16() - 0x8000
        let length = try reader.u24()
        // Places are kept relative to the zone before, or to the parent for the first child.
        if let previous {
            if kind == .page || kind == .paragraph || kind == .line {
                x += previous.xmin
                y = previous.ymin - (y + height)
            } else {
                x += previous.xmax
                y += previous.ymin
            }
            start += previous.start + previous.length
        } else if let parent {
            x += parent.xmin
            y = parent.ymax - (y + height)
            start += parent.start
        }
        var zone = Zone(kind: kind, xmin: x, ymin: y, xmax: x + width, ymax: y + height,
                        start: max(0, min(start, textLength)), length: max(0, min(length, textLength - max(0, start))))
        let children = try reader.u24()
        guard children <= reader.remaining else { throw PageBookError.damaged }
        var last: Zone?
        for _ in 0..<children {
            let child = try Self.zone(&reader, textLength: textLength, parent: zone, previous: last, depth: depth + 1, count: &count)
            zone.children.append(child)
            last = child
        }
        return zone
    }

    func string(of zone: Zone) -> String {
        let end = min(zone.start + zone.length, text.count)
        guard zone.start < end else { return "" }
        return String(decoding: text[zone.start..<end], as: UTF8.self)
    }

    /// The text as lines of words, each word with its rectangle turned by `place` (page pixels from the lower
    /// left to whatever the reader wants).
    func lines(_ place: (Zone) -> CGRect) -> [[(text: String, rect: CGRect)]] {
        var lines: [[(text: String, rect: CGRect)]] = []
        func words(of line: Zone) -> [(text: String, rect: CGRect)] {
            var words: [(text: String, rect: CGRect)] = []
            func collect(_ zone: Zone) {
                if zone.kind == .word || (zone.kind == .character && zone.children.isEmpty) || zone.children.isEmpty {
                    for piece in split(string(of: zone)) { words.append((piece, place(zone))) }
                    return
                }
                zone.children.forEach(collect)
            }
            if line.children.isEmpty {
                // A line without words: one rectangle for each of its words, shared.
                for piece in split(string(of: line)) { words.append((piece, place(line))) }
            } else {
                line.children.forEach(collect)
            }
            return words
        }
        func walk(_ zone: Zone) {
            if zone.kind == .line || zone.children.isEmpty || zone.children.allSatisfy({ $0.kind == .word || $0.kind == .character }) {
                let line = words(of: zone)
                if !line.isEmpty { lines.append(line) }
                return
            }
            zone.children.forEach(walk)
        }
        if let root {
            walk(root)
        } else if !text.isEmpty {
            for line in String(decoding: text, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let pieces = split(String(line))
                if !pieces.isEmpty { lines.append(pieces.map { ($0, .zero) }) }
            }
        }
        return lines
    }

    private func split(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{0B}" || $0 == "\u{1F}" || $0 == "\u{1D}" }).map(String.init)
    }
}

/// The outline of a document (NAVM, BZZ compressed): bookmarks with titles and links, in reading order.
enum DjVuOutline {
    struct Entry: Sendable, Equatable {
        var title: String
        var link: String
        var level: Int
    }

    static func entries(_ bytes: [UInt8]) throws -> [Entry] {
        var reader = ByteReader(bytes)
        guard !reader.atEnd else { return [] }
        let total = try reader.u16()
        var entries: [Entry] = []
        func read(level: Int) throws {
            guard level < 64, entries.count < total else { throw PageBookError.damaged }
            let children = try reader.u8()
            let title = String(decoding: try reader.take(try reader.u24()), as: UTF8.self)
            let link = String(decoding: try reader.take(try reader.u24()), as: UTF8.self)
            entries.append(Entry(title: title, link: link, level: level))
            for _ in 0..<children { try read(level: level + 1) }
        }
        while entries.count < total && !reader.atEnd { try read(level: 0) }
        return entries
    }
}

/// What the annotations (ANTa, or ANTz compressed) say of the book: only the title and the author of the
/// `metadata` list are read; the rest (links, zoom, colours) is left alone.
enum DjVuAnnotations {
    static func metadata(_ text: String) -> (title: String?, author: String?) {
        guard let start = text.range(of: "(metadata") else { return (nil, nil) }
        let rest = text[start.upperBound...]
        return (value("title", in: rest), value("author", in: rest))
    }

    /// The quoted value of `(key "value")`, with the format's backslash escapes.
    private static func value(_ key: String, in text: Substring) -> String? {
        guard let found = text.range(of: "(" + key) else { return nil }
        var index = found.upperBound
        while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
        guard index < text.endIndex, text[index] == "\"" else { return nil }
        index = text.index(after: index)
        var value = ""
        while index < text.endIndex, text[index] != "\"" {
            if text[index] == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { break }
                switch text[index] {
                case "n": value.append("\n")
                case "t": value.append("\t")
                default: value.append(text[index])
                }
            } else {
                value.append(text[index])
            }
            index = text.index(after: index)
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
