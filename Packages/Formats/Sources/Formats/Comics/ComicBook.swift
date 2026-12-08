import CoreGraphics
import Foundation
import ReaderCore
import Synchronization

/// A comic book: the pictures inside a CBZ, CBR or CB7 archive, or in a folder, in the natural order of their paths.
/// Pages are decoded when drawn, at the size asked for.
public final class ComicBook: PageBook {
    /// The bytes of decoded RAR and 7z pages kept on disk for one book.
    public static let defaultCacheLimit = 256 << 20

    private let store: any ComicStore
    /// Index in `store.entries` of each page, in reading order.
    private let pageEntries: [Int]
    private let infoEntry: Int?
    private let fileName: String
    private let sizes: Mutex<[CGSize?]>
    private let info = Mutex<ComicInfo??>(nil)
    /// The last pictures decoded for tiles of a zoomed page: one zoomed page is drawn as many tiles.
    private let decoded = CostCache<DecodeKey, CGImage>(limit: ComicBook.decodedByteLimit)

    private struct DecodeKey: Hashable, Sendable {
        var page: Int
        var longest: Int
    }

    /// The most pixels one decoded page may hold: 64 megapixels, 256 MB, or half that on a phone or tablet.
    /// Larger pages are decoded smaller.
    static var largestDecode: Int {
        #if os(iOS) || os(visionOS) || os(tvOS)
        32 << 20
        #else
        64 << 20
        #endif
    }

    /// The bytes of decoded pictures kept for the tiles of zoomed pages.
    static var decodedByteLimit: Int { largestDecode * 4 * 3 / 2 }

    public convenience init(url: URL, format: BookFormat) throws {
        try self.init(url: url, format: format, cacheLimit: Self.defaultCacheLimit)
    }

    /// Opens a comic book archive, or a folder of pictures. `cacheLimit` bounds the bytes of decoded RAR and 7z
    /// pages kept on disk.
    public convenience init(url: URL, format: BookFormat, cacheLimit: Int) throws {
        let store: any ComicStore
        let folder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        if folder {
            store = try ComicFolderStore(url: url)
        } else {
            let head: Data
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                head = try handle.read(upToCount: 8) ?? Data()
            } catch {
                throw PageBookError.damaged
            }
            switch ArchiveKind(signature: head) {
            case .zip: store = try ComicZipStore(url: url)
            case .rar: store = try Self.packed(ComicRARArchive(url: url), limit: cacheLimit)
            case .sevenZip: store = try Self.packed(ComicSevenZipArchive(url: url), limit: cacheLimit)
            case nil:
                // An empty ZIP starts with its end record; anything else is not an archive at all.
                throw head.isEmpty ? PageBookError.empty : PageBookError.damaged
            }
        }
        let name = folder ? url.lastPathComponent : BookFormat.stem(of: url.lastPathComponent)
        try self.init(store: store, fileName: name)
    }

    private static func packed(_ archive: any ComicPackedArchive, limit: Int) throws -> ComicCachedStore {
        // An archive that lists nothing at all is broken rather than empty.
        guard !archive.entries.isEmpty else { throw PageBookError.damaged }
        let pages = Set(archive.entries.indices.filter { ComicOrder.isPage(archive.entries[$0]) })
        return ComicCachedStore(archive: archive, pages: pages, limit: limit)
    }

    init(store: any ComicStore, fileName: String) throws {
        self.store = store
        self.fileName = fileName
        let entries = store.entries
        var pages = entries.indices.filter { ComicOrder.isPage(entries[$0]) && entries[$0].size != 0 }
        guard !pages.isEmpty else { throw PageBookError.empty }
        let open = pages.filter { !entries[$0].isEncrypted }
        guard !open.isEmpty else { throw PageBookError.protected }
        pages = open.sorted { ComicOrder.ascending(entries[$0].path, entries[$1].path) }
        pageEntries = pages
        sizes = Mutex(Array(repeating: nil, count: pages.count))
        // The one nearest the top of the archive, should there be several.
        infoEntry = entries.indices.filter { entries[$0].name.lowercased() == "comicinfo.xml" && !entries[$0].isEncrypted }
            .min { entries[$0].path.split(separator: "/").count < entries[$1].path.split(separator: "/").count }
    }

    /// The paths of the pages inside the book, in reading order.
    public var pagePaths: [String] { pageEntries.map { store.entries[$0].path } }

    /// ComicInfo.xml, read once when first asked for: in a solid archive it may sit behind every page.
    private var comicInfo: ComicInfo? {
        if let known = info.withLock({ $0 }) { return known }
        var found: ComicInfo?
        if let infoEntry, store.entries[infoEntry].size < 4 << 20, let bytes = try? store.bytes(infoEntry) {
            switch bytes {
            case .data(let data): found = ComicInfo(data: data)
            case .mapped(let file, let range): found = ComicInfo(data: file.data(range))
            }
        }
        info.withLock { $0 = .some(found) }
        return found
    }

    public var metadata: BookMetadata { ComicName.metadata(info: comicInfo, fileName: fileName) }

    public var pageCount: Int { pageEntries.count }

    public var direction: PageDirection? { comicInfo?.rightToLeft == true ? .rightToLeft : nil }

    public var coverPage: Int {
        guard let cover = comicInfo?.frontCover, cover < pageCount else { return 0 }
        return cover
    }

    public func isSpread(_ page: Int) -> Bool {
        if comicInfo?.doublePages.contains(page) == true { return true }
        let size = pageSize(page)
        return size.height > 0 && size.width > size.height * 1.15
    }

    /// A picture's pixels are its points. A page whose header cannot be read is `.zero`; drawing it says why.
    public func pageSize(_ page: Int) -> CGSize {
        guard pageEntries.indices.contains(page) else { return .zero }
        if let known = sizes.withLock({ $0[page] }) { return known }
        let size = readSize(page) ?? .zero
        sizes.withLock { $0[page] = size }
        return size
    }

    private func readSize(_ page: Int) -> CGSize? {
        let index = pageEntries[page]
        if let known = store.knownSize(index) { return known }
        let hint = ComicImage.typeHint(for: store.entries[index].name)
        guard let header = try? store.header(index) else { return nil }
        if let size = ComicImage.pixelSize(header.bytes, complete: header.complete, hint: hint) { return size }
        // The header did not fit in the start that was read.
        guard !header.complete, let whole = try? store.bytes(index) else { return nil }
        return ComicImage.pixelSize(whole, complete: true, hint: hint)
    }

    public func render(_ request: PageRenderRequest) throws -> CGImage {
        try Task.checkCancellation()
        guard pageEntries.indices.contains(request.page) else { throw PageBookError.noPage(request.page) }
        let size = pageSize(request.page)
        guard size.width > 0, size.height > 0 else { throw PageBookError.damaged }
        let whole = CGRect(origin: .zero, size: size)
        // A region reaching past the page keeps its size: the part outside is white, not stretched.
        let region = PageRenderRequest.sanitized(request.region) ?? whole
        let width = request.pixelWidth, height = request.pixelHeight
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, width > 0, height > 0, pixels <= PDFPageBook.maxPixels else { throw PageBookError.damaged }
        guard region.width > 0, region.height > 0, !region.intersection(whole).isNull, !region.intersection(whole).isEmpty else {
            guard let blank = ComicImage.blank(width: width, height: height) else { throw PageBookError.damaged }
            return blank
        }
        // Decode just large enough that the region covers the pixels asked for, never above the picture's own size.
        let scale = max(CGFloat(width) / region.width, CGFloat(height) / region.height)
        let full = max(size.width, size.height)
        var longest = min(full, (full * scale).rounded(.up))
        if !longest.isFinite { longest = full }
        let area = size.width * size.height * (longest / full) * (longest / full)
        if area > CGFloat(Self.largestDecode) { longest = (longest * (CGFloat(Self.largestDecode) / area).squareRoot()).rounded(.down) }
        let image = try decode(request.page, longest: max(Int(longest), 1), keep: request.region != nil)
        try Task.checkCancellation()
        guard let picture = ComicImage.render(image, pageSize: size, region: region, width: width, height: height) else { throw PageBookError.damaged }
        return picture
    }

    private func decode(_ page: Int, longest: Int, keep: Bool) throws -> CGImage {
        let key = DecodeKey(page: page, longest: longest)
        if keep, let image = decoded.value(for: key) { return image }
        let index = pageEntries[page]
        let bytes = try store.bytes(index)
        try Task.checkCancellation()
        guard let image = ComicImage.decode(bytes, longest: longest, maxPixels: Self.largestDecode,
                                            hint: ComicImage.typeHint(for: store.entries[index].name))
        else { throw PageBookError.damaged }
        if keep {
            let cost = image.bytesPerRow * image.height
            decoded.set(image, for: key, cost: min(cost, Self.decodedByteLimit))
        }
        return image
    }

    /// Lets go of decoded pictures and of what the archive keeps in memory.
    public func releaseCaches() {
        decoded.removeAll()
        store.releaseMemory()
    }
}
