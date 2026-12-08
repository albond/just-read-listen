import CoreGraphics
import Foundation
import ReaderCore

/// What a PDF's catalog and information dictionary say about the book: its title and author, the names of its
/// pages, its table of contents and the way its pages run. Read with CoreGraphics only, so it works on every
/// platform the package builds for.
enum PDFCatalog {
    // MARK: Metadata

    static func metadata(of document: CGPDFDocument, fileName: String) -> BookMetadata {
        var title: String?
        var author: String?
        if let info = document.info {
            title = PDFObjects.string(info, "Title").map(cleanTitle)
            author = PDFObjects.string(info, "Author")
        }
        let language = document.catalog.flatMap { PDFObjects.string($0, "Lang") }
        return DocumentSupport.metadata(title: title, author: author, language: language, cover: nil, fileName: fileName)
    }

    /// Titles that only repeat what made the file ("Microsoft Word - notes.docx", "Untitled") say nothing.
    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Microsoft Word - ", "Microsoft PowerPoint - ", "Microsoft Excel - "] where title.hasPrefix(prefix) {
            title = String(title.dropFirst(prefix.count))
            for ending in [".docx", ".doc", ".pptx", ".ppt", ".xlsx", ".xls", ".rtf"] where title.lowercased().hasSuffix(ending) {
                title = String(title.dropLast(ending.count))
            }
        }
        let lower = title.lowercased()
        if lower.hasPrefix("untitled") || lower == "title" || lower == "document" { return "" }
        return title
    }

    /// `/ViewerPreferences /Direction /R2L`: pages bound on the right.
    static func direction(of document: CGPDFDocument) -> PageDirection? {
        guard let catalog = document.catalog, let preferences = PDFObjects.dictionary(catalog, "ViewerPreferences"),
              let direction = PDFObjects.name(preferences, "Direction") else { return nil }
        switch direction {
        case "R2L": return .rightToLeft
        case "L2R": return .leftToRight
        default: return nil
        }
    }

    // MARK: Page labels

    /// One run of page labels from the `/PageLabels` number tree: from `start` on, pages are named
    /// `prefix` + their number in `style`, counted from `first`.
    struct LabelRange: Sendable, Equatable {
        var start: Int
        var style: String?
        var prefix: String
        var first: Int
    }

    static func labelRanges(of document: CGPDFDocument) -> [LabelRange] {
        guard let catalog = document.catalog, let tree = PDFObjects.dictionary(catalog, "PageLabels") else { return [] }
        var ranges: [LabelRange] = []
        PDFObjects.treeLeaves(tree, entries: "Nums") { key, value in
            guard let start = PDFObjects.integer(key), start >= 0, let label = PDFObjects.dictionary(value) else { return }
            ranges.append(LabelRange(start: start, style: PDFObjects.name(label, "S"),
                                     prefix: PDFObjects.string(label, "P") ?? "",
                                     first: max(PDFObjects.integer(label, "St") ?? 1, 1)))
        }
        return ranges.sorted { $0.start < $1.start }
    }

    /// The label of a page by the ranges; nil before the first range or when it would be the page's own number.
    static func label(ofPage page: Int, in ranges: [LabelRange]) -> String? {
        guard let range = ranges.last(where: { $0.start <= page }) else { return nil }
        let number = range.first + (page - range.start)
        let text: String = switch range.style {
        case "D": String(number)
        case "R": roman(number)
        case "r": roman(number).lowercased()
        case "A": letters(number)
        case "a": letters(number).lowercased()
        default: ""
        }
        let label = range.prefix + text
        if label.isEmpty || label == String(page + 1) { return nil }
        return label
    }

    static func roman(_ value: Int) -> String {
        FormatSupport.roman(value)
    }

    /// Letters the PDF way: A to Z, then AA to ZZ, then AAA, one letter repeated.
    static func letters(_ value: Int) -> String {
        FormatSupport.letters(value, upper: true)
    }

    // MARK: Outline

    /// The `/Outlines` tree as entries in reading order. Entries whose destination cannot be found take the page
    /// of the next entry that has one; untitled entries are left out.
    static func outline(of document: CGPDFDocument, limit: Int = 20_000) -> [PageOutlineEntry] {
        guard let catalog = document.catalog, let outlines = PDFObjects.dictionary(catalog, "Outlines"),
              let first = PDFObjects.dictionary(outlines, "First") else { return [] }
        let resolver = DestinationResolver(document: document, catalog: catalog)
        var entries: [(title: String, page: Int?, level: Int)] = []
        var seen = Set<CGPDFDictionaryRef>()
        func walk(_ start: CGPDFDictionaryRef, level: Int) {
            var item: CGPDFDictionaryRef? = start
            while let node = item, entries.count < limit, seen.insert(node).inserted {
                let title = TextTidy.text(PDFObjects.string(node, "Title") ?? "")
                let page = resolver.page(of: node)
                if !title.isEmpty { entries.append((title, page, level)) }
                if level < 32, let child = PDFObjects.dictionary(node, "First") {
                    walk(child, level: title.isEmpty ? level : level + 1)
                }
                item = PDFObjects.dictionary(node, "Next")
            }
        }
        walk(first, level: 0)
        var result: [PageOutlineEntry] = []
        var next: Int?
        for entry in entries.reversed() {
            if let page = entry.page { next = page }
            guard let page = entry.page ?? next else { continue }
            result.append(PageOutlineEntry(title: entry.title, page: page, level: entry.level))
        }
        return result.reversed()
    }

    /// Finds the page a link or an outline entry leads to: an explicit destination, a named one (the old
    /// `/Dests` dictionary or the `/Names /Dests` tree), or a go-to action.
    final class DestinationResolver {
        let catalog: CGPDFDictionaryRef
        let pageCount: Int
        private let pages: [CGPDFDictionaryRef: Int]
        private lazy var names: [Data: CGPDFObjectRef] = {
            var map: [Data: CGPDFObjectRef] = [:]
            if let tree = PDFObjects.dictionary(catalog, "Names").flatMap({ PDFObjects.dictionary($0, "Dests") }) {
                PDFObjects.treeLeaves(tree, entries: "Names") { key, value in
                    if let name = PDFObjects.bytes(key), map[name] == nil { map[name] = value }
                }
            }
            return map
        }()

        init(document: CGPDFDocument, catalog: CGPDFDictionaryRef) {
            self.catalog = catalog
            pageCount = document.numberOfPages
            var pages: [CGPDFDictionaryRef: Int] = [:]
            pages.reserveCapacity(pageCount)
            if pageCount > 0 {
                for number in 1...pageCount {
                    if let dictionary = document.page(at: number)?.dictionary { pages[dictionary] = number - 1 }
                }
            }
            self.pages = pages
        }

        /// The page of an outline item or a link annotation.
        func page(of item: CGPDFDictionaryRef) -> Int? {
            if let destination = PDFObjects.object(item, "Dest") { return page(ofDestination: destination, depth: 0) }
            if let action = PDFObjects.dictionary(item, "A"), PDFObjects.name(action, "S") == "GoTo",
               let destination = PDFObjects.object(action, "D") {
                return page(ofDestination: destination, depth: 0)
            }
            return nil
        }

        func page(ofDestination object: CGPDFObjectRef, depth: Int) -> Int? {
            guard depth < 8 else { return nil }
            switch CGPDFObjectGetType(object) {
            case .array:
                guard let array = PDFObjects.array(object), PDFObjects.count(array) > 0 else { return nil }
                if let page = PDFObjects.dictionary(array, 0) { return pages[page] }
                // Some writers put the page number in place of the page itself.
                if let number = PDFObjects.integer(array, 0), number >= 0, number < pageCount { return number }
                return nil
            case .dictionary:
                guard let dictionary = PDFObjects.dictionary(object), let inner = PDFObjects.object(dictionary, "D") else { return nil }
                return page(ofDestination: inner, depth: depth + 1)
            case .name:
                guard let name = PDFObjects.name(object), let dests = PDFObjects.dictionary(catalog, "Dests"),
                      let found = PDFObjects.object(dests, name) else { return nil }
                return page(ofDestination: found, depth: depth + 1)
            case .string:
                guard let name = PDFObjects.bytes(object), let found = names[name] else { return nil }
                return page(ofDestination: found, depth: depth + 1)
            default:
                return nil
            }
        }
    }

    // MARK: Pictures

    /// About how many bytes the pictures a page draws take once decoded.
    static func imageBytes(_ page: CGPDFPage) -> Int {
        guard let dictionary = page.dictionary, let object = PDFObjects.inherited(dictionary, "Resources"),
              let resources = PDFObjects.dictionary(object) else { return 0 }
        let own = PDFObjects.object(dictionary, "Resources") != nil
        var walk = ImageWalk(limit: own ? imageObjectLimit : sharedImageObjectLimit)
        return imageBytes(resources, depth: 0, walk: &walk)
    }

    /// How many objects of a page's own resources (its forms' included) are looked at, at most, for its pictures.
    static let imageObjectLimit = 4096
    /// How many of the resources a page shares with others through the page tree are looked at, at most.
    static let sharedImageObjectLimit = 64

    /// What a page's pictures were counted from so far: the objects looked at, the most that may be, and the streams
    /// already counted.
    private struct ImageWalk {
        var visited = 0
        let limit: Int
        var seen = Set<CGPDFStreamRef>()
    }

    private static func imageBytes(_ resources: CGPDFDictionaryRef, depth: Int, walk: inout ImageWalk) -> Int {
        guard let objects = PDFObjects.dictionary(resources, "XObject") else { return 0 }
        var total = 0
        var inner: [CGPDFDictionaryRef] = []
        var state = walk
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            state.visited += 1
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream, state.seen.insert(stream).inserted,
                  let entry = CGPDFStreamGetDictionary(stream) else {
                return state.visited < state.limit
            }
            switch PDFObjects.name(entry, "Subtype") {
            case "Image":
                total += decodedBytes(entry)
                var mask: CGPDFStreamRef?
                if CGPDFDictionaryGetStream(entry, "SMask", &mask), let mask, let maskEntry = CGPDFStreamGetDictionary(mask) {
                    total += decodedBytes(maskEntry)
                }
            case "Form":
                if depth < 3, let resources = PDFObjects.dictionary(entry, "Resources") { inner.append(resources) }
            default:
                break
            }
            return state.visited < state.limit
        }, nil)
        walk = state
        for resources in inner where walk.visited < walk.limit {
            total += imageBytes(resources, depth: depth + 1, walk: &walk)
        }
        return total
    }

    /// One image decoded: a byte for each colour component of each pixel.
    private static func decodedBytes(_ image: CGPDFDictionaryRef) -> Int {
        // Sides past a million pixels are not drawn anyway; the bound keeps the product from overflowing.
        let width = min(max(PDFObjects.integer(image, "Width") ?? 0, 0), 1 << 20)
        let height = min(max(PDFObjects.integer(image, "Height") ?? 0, 0), 1 << 20)
        var isMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(image, "ImageMask", &isMask), isMask != 0 { return width * height }
        return width * height * (PDFObjects.object(image, "ColorSpace").map { colourComponents($0, depth: 0) } ?? 3)
    }

    /// The colour components of a colour space: a device or calibrated space by its name, or an array naming one
    /// (`[/ICCBased stream]` by the stream's `/N`, `[/Indexed base hival lookup]` one index a pixel, `[/DeviceN
    /// [names] …]` one a name). Three when it can't be told.
    static func colourComponents(_ space: CGPDFObjectRef, depth: Int = 0) -> Int {
        if let name = PDFObjects.name(space) { return colourComponents(named: name) ?? 3 }
        guard depth < 4, let array = PDFObjects.array(space), PDFObjects.count(array) > 0,
              let family = PDFObjects.object(array, 0).flatMap(PDFObjects.name) else { return 3 }
        switch family {
        case "ICCBased":
            var stream: CGPDFStreamRef?
            guard CGPDFArrayGetStream(array, 1, &stream), let stream, let entry = CGPDFStreamGetDictionary(stream) else { return 3 }
            if let count = PDFObjects.integer(entry, "N"), (1...4).contains(count) { return count }
            // No count: the space it stands in for.
            return PDFObjects.object(entry, "Alternate").map { colourComponents($0, depth: depth + 1) } ?? 3
        case "Indexed", "I", "Separation", "Pattern":
            return 1
        case "DeviceN":
            var names: CGPDFArrayRef?
            guard CGPDFArrayGetArray(array, 1, &names), let names else { return 3 }
            return min(max(PDFObjects.count(names), 1), 32)
        default:
            return colourComponents(named: family) ?? 3
        }
    }

    private static func colourComponents(named name: String) -> Int? {
        switch name {
        case "DeviceGray", "CalGray", "G": 1
        case "DeviceRGB", "CalRGB", "Lab", "RGB": 3
        case "DeviceCMYK", "CMYK": 4
        default: nil
        }
    }

    // MARK: Text

    /// The names of the fonts the page draws with, its forms' included ("" for a font that names none).
    static func fontNames(_ page: CGPDFPage) -> [String] {
        guard let dictionary = page.dictionary, let object = PDFObjects.inherited(dictionary, "Resources"),
              let resources = PDFObjects.dictionary(object) else { return [] }
        var names: [String] = []
        fontNames(resources, depth: 0, into: &names)
        return names
    }

    /// The font a text layer recognized from a scan is set in (Tesseract's, and Internet Archive scans'): it draws
    /// nothing, so the picture of the page is all that shows. A subset of it is named with a tag before a "+".
    static func isRecognizedTextFont(_ name: String) -> Bool {
        (name.split(separator: "+", maxSplits: 1).last.map(String.init) ?? name) == "GlyphLessFont"
    }

    private static func fontNames(_ resources: CGPDFDictionaryRef, depth: Int, into names: inout [String]) {
        if let fonts = PDFObjects.dictionary(resources, "Font") {
            var found: [String] = []
            CGPDFDictionaryApplyBlock(fonts, { _, object, _ in
                found.append(PDFObjects.dictionary(object).flatMap { PDFObjects.name($0, "BaseFont") } ?? "")
                return found.count < 64
            }, nil)
            names += found
        }
        guard depth < 3, let objects = PDFObjects.dictionary(resources, "XObject") else { return }
        var visited = 0
        // Forms the page draws may hold its fonts: look a few levels in, a few dozen forms at most.
        var inner: [CGPDFDictionaryRef] = []
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            visited += 1
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream, let form = CGPDFStreamGetDictionary(stream),
               PDFObjects.name(form, "Subtype") == "Form", let resources = PDFObjects.dictionary(form, "Resources") {
                inner.append(resources)
            }
            return visited < 32
        }, nil)
        for resources in inner { fontNames(resources, depth: depth + 1, into: &names) }
    }
}
