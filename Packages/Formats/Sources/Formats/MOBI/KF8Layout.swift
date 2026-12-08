import Foundation

/// How the text of a KF8 book is laid out. The text is cut into flows (FDST): the first holds the markup,
/// the others stylesheets and SVG. The markup flow holds, for every part, a skeleton (the document with
/// its `<body>` emptied) followed by the fragments that are put back into it at given positions.
struct KF8Layout: Sendable {
    struct Fragment: Sendable {
        /// Where the fragment goes, as a position in the text: counted as if every fragment before it were in place.
        var insert: Int
        var length: Int
    }

    struct Part: Sendable {
        /// Where the skeleton starts in the text, and how long it is.
        var start: Int
        var skeletonLength: Int
        var fragments: [Fragment]

        /// The skeleton and its fragments together.
        var length: Int {
            var total = max(0, skeletonLength)
            for fragment in fragments where fragment.length > 0 {
                let (next, overflow) = total.addingReportingOverflow(fragment.length)
                if overflow { return Int.max - max(0, start) }
                total = next
            }
            return total
        }
        var range: Range<Int> {
            let lower = max(0, start)
            let (upper, overflow) = lower.addingReportingOverflow(max(0, length))
            return lower..<(overflow ? Int.max : max(lower, upper))
        }
    }

    struct Entry: Sendable {
        var part: Int
        var title: String
    }

    let flows: [Range<Int>]
    let parts: [Part]
    /// Entries of the table of contents in order, each with the part it points into.
    let contents: [Entry]

    init(store: MOBIStore) throws {
        let header = store.header
        let database = store.database
        var flows: [Range<Int>] = []
        if let record = header.fdstRecord {
            let fdst = BigEndian(database.record(record))
            if fdst.starts(with: "FDST"), let count = fdst.u32(8) {
                for flow in 0..<min(Int(count), 4096) {
                    guard let start = fdst.u32(12 + flow * 8), let end = fdst.u32(16 + flow * 8), end >= start else { break }
                    flows.append(Int(start)..<Int(end))
                }
            }
        }
        if flows.isEmpty { flows = [0..<store.length] }
        self.flows = flows

        let decode = { (bytes: Data) in MOBIText.decode(bytes, utf8: header.utf8) }
        guard let skeletonRecord = header.skeletonIndex, let fragmentRecord = header.fragmentIndex else {
            throw MOBIError.damaged("the skeleton table is missing")
        }
        let skeletons = try MOBIIndex(database: database, record: skeletonRecord, decode: decode)
        let fragmentIndex = try MOBIIndex(database: database, record: fragmentRecord, decode: decode)
        let fragments = fragmentIndex.entries.map { entry -> Fragment in
            let insert = Int(entry.name.trimmingCharacters(in: .whitespaces)) ?? 0
            let length = entry.value(6, 1) ?? 0
            return Fragment(insert: max(0, insert), length: max(0, length))
        }
        var parts: [Part] = []
        var next = 0
        for skeleton in skeletons.entries {
            let rawCount = skeleton.value(1) ?? 0
            guard rawCount >= 0, let start = skeleton.value(6, 0), let length = skeleton.value(6, 1),
                  start >= 0, length >= 0 else { continue }
            let from = min(next, fragments.count)
            let to = from + min(rawCount, fragments.count - from)
            let taken = Array(fragments[from..<to])
            next = to
            parts.append(Part(start: start, skeletonLength: length, fragments: taken))
        }
        guard !parts.isEmpty else { throw MOBIError.damaged("the book has no parts") }
        self.parts = parts

        var contents: [Entry] = []
        if let record = header.ncxIndex, let index = try? MOBIIndex(database: database, record: record, decode: decode) {
            for entry in index.entries {
                let title = entry.value(3).flatMap { index.strings[$0] }.map(MOBIBook.clean) ?? ""
                guard !title.isEmpty else { continue }
                var position: Int?
                if let fragment = entry.value(6, 0), let offset = entry.value(6, 1), offset >= 0, fragments.indices.contains(fragment) {
                    let (sum, overflow) = fragments[fragment].insert.addingReportingOverflow(offset)
                    if !overflow { position = sum }
                } else {
                    position = entry.value(1)
                }
                guard let position, let part = Self.part(containing: position, in: parts) else { continue }
                contents.append(Entry(part: part, title: title))
            }
        }
        self.contents = contents
    }

    /// The part whose stretch of text holds `position`.
    static func part(containing position: Int, in parts: [Part]) -> Int? {
        var low = 0, high = parts.count - 1
        var found: Int?
        while low <= high {
            let middle = (low + high) / 2
            if parts[middle].start <= position {
                found = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    /// The markup of one part: its skeleton with every fragment put back in.
    func assemble(_ index: Int, from store: MOBIStore) -> Data {
        guard parts.indices.contains(index) else { return Data() }
        let part = parts[index]
        guard part.skeletonLength >= 0 else { return Data() }
        let text = store.text(part.range)
        let skeletonLength = min(part.skeletonLength, text.count)
        var document = [UInt8](text.prefix(skeletonLength))
        var cursor = skeletonLength
        for fragment in part.fragments {
            guard fragment.insert >= 0, fragment.length >= 0 else { continue }
            guard cursor < text.count else { break }
            let end = cursor + min(fragment.length, text.count - cursor)
            let slice = text[(text.startIndex + cursor)..<(text.startIndex + end)]
            let at = min(max(fragment.insert - part.start, 0), document.count)
            document.insert(contentsOf: slice, at: at)
            cursor = end
        }
        return Data(document)
    }
}
