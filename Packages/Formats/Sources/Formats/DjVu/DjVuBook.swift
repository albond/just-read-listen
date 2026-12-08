import CoreGraphics
import Foundation
import ReaderCore
import Synchronization

/// A DjVu file read page by page with a decoder of its own: single page, bundled, indirect or lone IW44 picture.
/// Pages are decoded when rendered; hidden text, outline and annotations are read from their chunks.
public final class DjVuBook: PageBook {
    /// The largest bitmap a render makes.
    public static let maxPixels = 16_384 * 16_384
    /// Decoded page layers kept, by count and by bytes.
    static let cachedPages = 4
    static let cachedBytes = 64 << 20
    static let cachedDictionaries = 8
    static let cachedDictionaryBytes = 64 << 20
    /// The most one kept entry may take: the newest page's layers or picture stay over the byte limits, so the
    /// tiles of a zoomed page share them, but never above this.
    static var largestKept: Int { FormatSupport.maxEntryBytes }
    /// Pictures this small (thumbnails, margin probes) do not push the page being read out of the caches.
    static let smallRender = 512 * 512
    static let layerChunks: Set<String> = ["Sjbz", "BG44", "FG44", "PM44", "BM44", "FGbz", "BGjp", "BG2k", "FGjp", "FG2k", "INCL"]

    struct Component: Sendable {
        var id: String
        var name: String
        var data: Data
        var form: IFFChunk
    }

    struct Page: Sendable {
        var id: String
        /// Nil when the page's file of an indirect document is missing.
        var component: Component?
        var info: DjVuPageInfo
        var label: String?
    }

    public let metadata: BookMetadata
    public let outline: [PageOutlineEntry]
    public let hasText: Bool
    /// A DjVu file is pictures of pages: its text, when it has any, was recognized from them.
    public var textIsRecognized: Bool { hasText }
    private let pages: [Page]
    private let includes: [String: Component]
    private let layerCache = CostCache<Int, DjVuLayers>(limit: cachedBytes)
    private let dictionaryCache = CostCache<String, JB2Dictionary>(limit: cachedDictionaryBytes)
    /// Bands of layers rebuilt at a scale and JPEG layers decoded at a size, by page and `DjVuPictureSource` key, held
    /// by their bytes: the tiles of a zoomed page share them, and panning rebuilds only the bands it comes to. A memory
    /// warning empties it.
    private let bandBytes: Int
    private let pictureCache = CostCache<[Int], DjVuPicture>(limit: cachedPictureBytes)
    static let cachedPictureBytes = ProcessMemory.budget(share: 96, lower: 24 << 20, upper: 64 << 20)
    /// How often layers were decoded and bands rebuilt, for tests.
    private let work = Mutex<(layers: Int, bands: Int)>((0, 0))
    var workDone: (layers: Int, bands: Int) { work.withLock { $0 } }

    public convenience init(url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw PageBookError.damaged
        }
        try self.init(data: data, name: url.deletingPathExtension().lastPathComponent, folder: url.deletingLastPathComponent())
    }

    /// Reads a DjVu file from its bytes. `folder` is where the page files of an indirect document are. `bandBytes`
    /// sizes the bands IW44 layers are rebuilt in (see `DjVuCompositor.bandBytes`).
    init(data: Data, name: String, folder: URL?, bandBytes: Int = DjVuCompositor.bandBytes) throws {
        self.bandBytes = bandBytes
        let root = try IFF.file(data)
        var pages: [Page] = []
        var includes: [String: Component] = [:]
        var annotations: [Component] = []
        var navigation: [UInt8]?
        switch root.form {
        case "DJVU":
            let component = Component(id: name, name: name, data: data, form: root)
            pages = [try Self.page(component, id: name, label: nil)]
            annotations = [component]
        case "PM44", "BM44":
            guard let first = root.children.first, first.id == root.form else { throw PageBookError.damaged }
            var header = ByteReader(IFF.bytes(data, first.range))
            guard try header.u8() == 0 else { throw PageBookError.damaged }
            _ = try header.take(3)
            let width = try header.u16(), height = try header.u16()
            guard width > 0, height > 0 else { throw PageBookError.damaged }
            pages = [Page(id: name, component: Component(id: name, name: name, data: data, form: root),
                          info: DjVuPageInfo(width: width, height: height, dpi: 100), label: nil)]
        case "DJVM":
            guard let dirm = root.first("DIRM") else { throw PageBookError.unsupported("This old DjVu file") }
            guard dirm.complete else { throw PageBookError.damaged }
            let directory = try DjVuDirectory(IFF.bytes(data, dirm.range))
            if let navm = root.first("NAVM") { navigation = IFF.bytes(data, navm.range) }
            for file in directory.files {
                let component = Self.component(file, in: data, bundled: directory.bundled, folder: folder)
                switch file.kind {
                case .page:
                    let label = file.title.flatMap { $0.isEmpty || $0 == file.id || $0 == file.name ? nil : $0 }
                    if let component, let page = try? Self.page(component, id: file.id, label: label) {
                        pages.append(page)
                    } else {
                        // Its file is missing or broken: the page keeps its place and fails when drawn.
                        pages.append(Page(id: file.id, component: nil, info: DjVuPageInfo(width: 2550, height: 3300), label: label))
                    }
                    if pages.count == 1, let component { annotations.append(component) }
                case .sharedAnnotations:
                    if let component { annotations.insert(component, at: 0) }
                    fallthrough
                case .include, .thumbnails:
                    if let component {
                        includes[file.id] = component
                        if file.name != file.id, includes[file.name] == nil { includes[file.name] = component }
                    }
                }
            }
            guard pages.contains(where: { $0.component != nil }) else {
                throw directory.bundled ? PageBookError.damaged : PageBookError.unsupported("A DjVu index without its page files")
            }
            // Pages known only by their file: give them the size of a page that opened.
            if let size = pages.first(where: { $0.component != nil })?.info {
                for index in pages.indices where pages[index].component == nil {
                    pages[index].info = DjVuPageInfo(width: size.width, height: size.height, dpi: size.dpi)
                }
            }
        case "DJVI", "THUM":
            throw PageBookError.empty
        default:
            throw PageBookError.unsupported("This DjVu file")
        }
        guard !pages.isEmpty else { throw PageBookError.empty }
        self.pages = pages
        self.includes = includes
        hasText = pages.contains { page in page.component?.form.children.contains { $0.id == "TXTz" || $0.id == "TXTa" } ?? false }

        var title: String?, author: String?
        for component in annotations where title == nil && author == nil {
            for chunk in component.form.children where chunk.id == "ANTa" || chunk.id == "ANTz" {
                let raw = IFF.bytes(component.data, chunk.range)
                guard let bytes = chunk.id == "ANTz" ? try? BZZ.decode(raw, limit: max(1 << 18, raw.count * 64)) : raw else { continue }
                let found = DjVuAnnotations.metadata(String(decoding: bytes, as: UTF8.self))
                title = title ?? found.title
                author = author ?? found.author
            }
        }
        metadata = DocumentSupport.metadata(title: title, author: author, language: nil, cover: nil, fileName: name)

        var outline: [PageOutlineEntry] = []
        if let navigation, let bytes = try? BZZ.decode(navigation, limit: max(1 << 18, navigation.count * 64)), let entries = try? DjVuOutline.entries(bytes) {
            for entry in entries {
                guard let page = Self.page(forLink: entry.link, in: pages) else { continue }
                outline.append(PageOutlineEntry(title: entry.title.trimmingCharacters(in: .whitespacesAndNewlines), page: page, level: entry.level))
            }
        }
        self.outline = outline
    }

    private static func component(_ file: DjVuDirectory.File, in data: Data, bundled: Bool, folder: URL?) -> Component? {
        if bundled {
            guard let offset = file.offset, let form = try? IFF.chunk(in: data, at: offset), form.id == "FORM" else { return nil }
            return Component(id: file.id, name: file.name, data: data, form: form)
        }
        guard let folder, let name = safeName(file.name.isEmpty ? file.id : file.name) else { return nil }
        let url = folder.appendingPathComponent(name)
        guard let bytes = try? Data(contentsOf: url, options: .alwaysMapped), let form = try? IFF.file(bytes) else { return nil }
        return Component(id: file.id, name: file.name, data: bytes, form: form)
    }

    /// A page file's name from an index, only when it names a file in the index's own folder: names from the file
    /// are not trusted to stay there.
    static func safeName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains("\\"),
              !trimmed.contains("\0") else { return nil }
        return trimmed
    }

    private static func page(_ component: Component, id: String, label: String?) throws -> Page {
        guard component.form.form == "DJVU", let chunk = component.form.first("INFO") else { throw PageBookError.damaged }
        return Page(id: id, component: component, info: try DjVuPageInfo(IFF.bytes(component.data, chunk.range)), label: label)
    }

    /// The page an outline link leads to: "#12" (a page number from 1) or "#name" (a page's file).
    static func page(forLink link: String, in pages: [Page]) -> Int? {
        var target = link.trimmingCharacters(in: .whitespaces)
        if target.hasPrefix("#") { target.removeFirst() }
        guard !target.isEmpty else { return nil }
        if let index = pages.firstIndex(where: { $0.id == target || $0.label == target || $0.component?.name == target }) { return index }
        if let number = Int(target), number >= 1, number <= pages.count { return number - 1 }
        return nil
    }

    // MARK: PageBook

    public var pageCount: Int { pages.count }

    public func pageSize(_ page: Int) -> CGSize {
        pages.indices.contains(page) ? pages[page].info.shownPoints : .zero
    }

    public func label(ofPage page: Int) -> String? {
        pages.indices.contains(page) ? pages[page].label : nil
    }

    public func render(_ request: PageRenderRequest) throws -> CGImage {
        try Task.checkCancellation()
        guard pages.indices.contains(request.page) else { throw PageBookError.noPage(request.page) }
        let info = pages[request.page].info
        let (totalPixels, overflow) = request.pixelWidth.multipliedReportingOverflow(by: request.pixelHeight)
        guard !overflow, request.pixelWidth > 0, request.pixelHeight > 0, totalPixels <= Self.maxPixels else {
            throw PageBookError.damaged
        }
        let region = PageRenderRequest.sanitized(request.region) ?? CGRect(origin: .zero, size: info.shownPoints)
        guard region.width > 0, region.height > 0,
              region.minX.isFinite, region.minY.isFinite, region.width.isFinite, region.height.isFinite,
              region.maxX.isFinite, region.maxY.isFinite else {
            throw PageBookError.damaged
        }
        let upright = info.upright(region)
        let scale = CGFloat(info.dpi) / 72
        let pixels = CGRect(x: upright.minX * scale, y: upright.minY * scale, width: upright.width * scale, height: upright.height * scale)
        guard pixels.origin.x.isFinite, pixels.origin.y.isFinite, pixels.width.isFinite, pixels.height.isFinite,
              pixels.maxX.isFinite, pixels.maxY.isFinite else {
            throw PageBookError.damaged
        }
        var width = request.pixelWidth, height = request.pixelHeight
        if info.turns % 2 == 1 { swap(&width, &height) }
        let small = totalPixels <= Self.smallRender
        let layers = try self.layers(of: request.page, keep: !small)
        try Task.checkCancellation()
        let page = request.page
        let image = try DjVuCompositor.draw(layers, info: info, region: pixels, width: width, height: height,
                                            bandBytes: bandBytes) { key, make in
            small ? self.counted(make) : self.picture(key: [page] + key, make: make)
        }
        try Task.checkCancellation()
        return info.turns == 0 ? image : try Self.turn(image, turns: info.turns)
    }

    public func text(ofPage page: Int) throws -> PageText? {
        guard pages.indices.contains(page) else { throw PageBookError.noPage(page) }
        let info = pages[page].info
        guard let component = pages[page].component,
              let chunk = component.form.children.first(where: { $0.id == "TXTz" || $0.id == "TXTa" }) else { return nil }
        guard chunk.complete else { throw PageBookError.damaged }
        let raw = IFF.bytes(component.data, chunk.range)
        // Text packs to about a quarter; a stream that claims far more is broken.
        let bytes = chunk.id == "TXTz" ? try BZZ.decode(raw, limit: max(1 << 18, raw.count * 64)) : raw
        let layer = try DjVuTextLayer(bytes)
        let scale = 72 / CGFloat(info.dpi)
        let height = CGFloat(info.height)
        let lines = layer.lines { zone in
            info.shown(CGRect(x: CGFloat(zone.xmin) * scale, y: (height - CGFloat(zone.ymax)) * scale,
                              width: CGFloat(zone.xmax - zone.xmin) * scale, height: CGFloat(zone.ymax - zone.ymin) * scale))
        }
        return lines.isEmpty ? nil : PageText(lines: lines)
    }

    // MARK: Layers

    /// The decoded layers of a page; `keep` false uses kept layers but does not keep new ones.
    func layers(of index: Int, keep: Bool = true) throws -> DjVuLayers {
        if let cached = layerCache.value(for: index) { return cached }
        guard let component = pages[index].component else { throw PageBookError.damaged }
        let form = component.form
        var layers = DjVuLayers()
        var background = IW44Image(), foreground = IW44Image()
        // A layer is never larger than its page (a lone IW44 file is its own page).
        let info = pages[index].info
        let limit = (width: info.width + 32, height: info.height + 32)
        for chunk in form.children {
            if !chunk.complete && Self.layerChunks.contains(chunk.id) { throw PageBookError.damaged }
            switch chunk.id {
            case "Sjbz":
                guard layers.mask == nil else { continue }
                layers.mask = try JB2Decoder.image(IFF.bytes(component.data, chunk.range)) {
                    try self.dictionary(for: component, depth: 0)
                }
            case "BG44", "PM44", "BM44":
                try Task.checkCancellation()
                try background.decode(chunk: IFF.bytes(component.data, chunk.range), limit: limit)
            case "FG44":
                try Task.checkCancellation()
                try foreground.decode(chunk: IFF.bytes(component.data, chunk.range), limit: limit)
            case "FGbz":
                layers.palette = try DjVuPalette(IFF.bytes(component.data, chunk.range))
            case "BGjp", "BG2k":
                layers.backgroundPicture = Data(IFF.bytes(component.data, chunk.range))
            case "FGjp", "FG2k":
                layers.foregroundPicture = Data(IFF.bytes(component.data, chunk.range))
            default:
                break
            }
        }
        // A G4 (MMR) mask is not read: a page that has nothing else would come out blank, so it says so instead.
        if layers.mask == nil && form.first("Smmr") != nil && background.isEmpty && layers.backgroundPicture == nil {
            throw PageBookError.unsupported("DjVu pages with MMR masks")
        }
        // Only the coefficients the finest rebuild needs are kept, so even a very large page's layers stay cached.
        if !background.isEmpty {
            background.compact(finest: DjVuCompositor.finestSubsample(width: background.width, height: background.height))
            layers.background = background
        }
        if !foreground.isEmpty {
            foreground.compact(finest: DjVuCompositor.finestSubsample(width: foreground.width, height: foreground.height))
            layers.foreground = foreground
        }
        work.withLock { $0.layers += 1 }
        guard keep, layers.byteCount <= Self.largestKept else { return layers }
        layerCache.set(layers, for: index, cost: min(layers.byteCount, Self.cachedBytes))
        return layers
    }

    /// How many entries each cache keeps, for tests: layers, pictures, dictionaries.
    var cacheCounts: (layers: Int, pictures: Int, dictionaries: Int) {
        (layerCache.count, pictureCache.count, dictionaryCache.count)
    }

    public func releaseCaches() {
        layerCache.removeAll()
        pictureCache.removeAll()
        dictionaryCache.removeAll()
    }

    private func picture(key: [Int], make: () -> DjVuPicture?) -> DjVuPicture? {
        if let found = pictureCache.value(for: key) { return found }
        guard let made = counted(make) else { return nil }
        pictureCache.set(made, for: key, cost: made.bytes)
        return made
    }

    private func counted(_ make: () -> DjVuPicture?) -> DjVuPicture? {
        work.withLock { $0.bands += 1 }
        return make()
    }

    /// The shared shapes a page (or a dictionary) names with its INCL chunks.
    private func dictionary(for component: Component, depth: Int) throws -> JB2Dictionary? {
        guard depth < 4 else { throw PageBookError.damaged }
        for chunk in component.form.all("INCL") {
            let id = String(decoding: IFF.bytes(component.data, chunk.range), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
            guard let shared = includes[id], let djbz = shared.form.first("Djbz") else { continue }
            guard djbz.complete else { throw PageBookError.damaged }
            if let cached = dictionaryCache.value(for: id) { return cached }
            let dictionary = try JB2Decoder.dictionary(IFF.bytes(shared.data, djbz.range)) {
                try self.dictionary(for: shared, depth: depth + 1)
            }
            if dictionary.byteCount <= Self.largestKept {
                dictionaryCache.set(dictionary, for: id, cost: min(dictionary.byteCount, Self.cachedDictionaryBytes))
            }
            return dictionary
        }
        return nil
    }

    /// A picture turned by quarter turns counter-clockwise.
    static func turn(_ image: CGImage, turns: Int) throws -> CGImage {
        let w = image.width, h = image.height
        let odd = turns % 2 == 1
        guard let space = image.colorSpace,
              let context = CGContext(data: nil, width: odd ? h : w, height: odd ? w : h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: image.bitmapInfo.rawValue & CGBitmapInfo.alphaInfoMask.rawValue)
        else { throw PageBookError.damaged }
        switch turns {
        case 1:
            context.translateBy(x: CGFloat(h), y: 0)
            context.rotate(by: .pi / 2)
        case 2:
            context.translateBy(x: CGFloat(w), y: CGFloat(h))
            context.rotate(by: .pi)
        default:
            context.translateBy(x: 0, y: CGFloat(w))
            context.rotate(by: -.pi / 2)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let turned = context.makeImage() else { throw PageBookError.damaged }
        return turned
    }
}
