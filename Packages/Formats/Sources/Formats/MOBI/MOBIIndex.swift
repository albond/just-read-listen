import Foundation

/// An index of a Mobipocket file (INDX records): the table of contents, and in KF8 the skeleton and fragment
/// tables. The first record describes the tags each entry may have (TAGX); the records after it hold the
/// entries; then come the CNCX records with the strings the entries point to.
struct MOBIIndex {
    struct Entry {
        /// The entry's name: a number, a position or "SKEL0000000", as bytes of text.
        var name: String
        /// Tag number to its values.
        var tags: [Int: [Int]]

        func value(_ tag: Int, _ position: Int = 0) -> Int? {
            guard let values = tags[tag], values.indices.contains(position) else { return nil }
            return values[position]
        }
    }

    private struct TagDefinition {
        var tag: Int
        var valuesPerEntry: Int
        var mask: Int
        var endOfControlByte: Bool
    }

    private(set) var entries: [Entry] = []
    /// Strings of the CNCX records, by offset: record number times 0x10000 plus the offset inside it.
    private(set) var strings: [Int: String] = [:]

    /// `record` is the number of the index's first record; `encoding` reads the CNCX strings.
    init(database: PalmDatabase, record: Int, decode: (Data) -> String) throws {
        let primary = BigEndian(database.record(record))
        guard primary.starts(with: "INDX"), let headerLength = primary.index(4), let recordCount = primary.index(24) else {
            throw MOBIError.damaged("an index is missing")
        }
        let stringRecords = primary.index(52) ?? 0
        guard primary.starts(with: "TAGX", at: headerLength), let tagxLength = primary.index(headerLength + 4),
              let controlBytes = primary.index(headerLength + 8) else {
            throw MOBIError.damaged("an index has no tag table")
        }
        var definitions: [TagDefinition] = []
        var offset = headerLength + 12
        while offset + 4 <= headerLength + tagxLength {
            guard let tag = primary.u8(offset), let per = primary.u8(offset + 1), let mask = primary.u8(offset + 2),
                  let end = primary.u8(offset + 3) else { break }
            definitions.append(TagDefinition(tag: Int(tag), valuesPerEntry: Int(per), mask: Int(mask), endOfControlByte: end == 1))
            offset += 4
        }
        // A file that claims thousands of index records is damaged; the database bounds it.
        let count = min(recordCount, database.count - record - 1)
        if count > 0 {
            for part in 1...count {
                let data = database.record(record + part)
                Self.readEntries(BigEndian(data), definitions: definitions, controlBytes: controlBytes, into: &entries)
            }
        }
        for part in 0..<min(stringRecords, max(0, database.count - record - 1 - count)) {
            Self.readStrings(BigEndian(database.record(record + count + 1 + part)), base: part * 0x10000, decode: decode, into: &strings)
        }
    }

    private static func readEntries(_ data: BigEndian, definitions: [TagDefinition], controlBytes: Int, into entries: inout [Entry]) {
        guard data.starts(with: "INDX"), let idxt = data.index(20), let count = data.index(24), data.starts(with: "IDXT", at: idxt) else { return }
        var starts: [Int] = []
        for entry in 0..<count {
            guard let start = data.u16(idxt + 4 + entry * 2) else { break }
            starts.append(Int(start))
        }
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1] : idxt
            guard let nameLength = data.u8(start), let nameBytes = data.bytes(start + 1, Int(nameLength)), end > start else { continue }
            let name = String(decoding: nameBytes, as: UTF8.self)
            let tags = tagMap(data, definitions: definitions, controlBytes: controlBytes, start: start + 1 + Int(nameLength), end: end)
            entries.append(Entry(name: name, tags: tags))
        }
    }

    /// Reads the values of one entry. The control bytes say which tags are present and how many values each
    /// has: a count packed in the mask's bits, or, when every bit of a wide mask is set, a byte length.
    private static func tagMap(_ data: BigEndian, definitions: [TagDefinition], controlBytes: Int, start: Int, end: Int) -> [Int: [Int]] {
        var present: [(tag: Int, count: Int?, byteLength: Int?, per: Int)] = []
        var controlIndex = 0
        var cursor = start + controlBytes
        for definition in definitions {
            if definition.endOfControlByte { controlIndex += 1; continue }
            guard definition.mask != 0, let control = data.u8(start + controlIndex) else { continue }
            var value = Int(control) & definition.mask
            guard value != 0 else { continue }
            if value == definition.mask, definition.mask.nonzeroBitCount > 1 {
                let (length, consumed) = varint(data, at: cursor, end: end)
                cursor += consumed
                present.append((definition.tag, nil, length, definition.valuesPerEntry))
            } else {
                var mask = definition.mask
                while mask & 1 == 0 { mask >>= 1; value >>= 1 }
                present.append((definition.tag, value, nil, definition.valuesPerEntry))
            }
        }
        var tags: [Int: [Int]] = [:]
        for item in present {
            var values: [Int] = []
            if let count = item.count {
                for _ in 0..<(count * item.per) {
                    guard cursor < end else { break }
                    let (value, consumed) = varint(data, at: cursor, end: end)
                    cursor += consumed
                    values.append(value)
                }
            } else if let length = item.byteLength {
                let stop = min(cursor + length, end)
                while cursor < stop {
                    let (value, consumed) = varint(data, at: cursor, end: stop)
                    cursor += consumed
                    values.append(value)
                }
            }
            tags[item.tag] = values
        }
        return tags
    }

    /// A number of 7-bit groups, most significant first; the last byte has its top bit set. Five bytes at most,
    /// which hold any 32-bit value, so a damaged table cannot make numbers that overflow when added.
    static func varint(_ data: BigEndian, at offset: Int, end: Int) -> (value: Int, consumed: Int) {
        var value = 0
        var consumed = 0
        while offset + consumed < end, consumed < 5, let byte = data.u8(offset + consumed) {
            consumed += 1
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 != 0 { break }
        }
        return (value, max(consumed, 1))
    }

    private static func readStrings(_ data: BigEndian, base: Int, decode: (Data) -> String, into strings: inout [Int: String]) {
        var offset = 0
        while offset < data.count {
            let (length, consumed) = varint(data, at: offset, end: data.count)
            guard length > 0, let bytes = data.bytes(offset + consumed, length) else { break }
            strings[base + offset] = decode(bytes)
            offset += consumed + length
        }
    }
}
