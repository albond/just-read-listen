import CoreGraphics
import Foundation
import ReaderCore
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// A PDF file read page by page with CoreGraphics, rendering through a small pool of documents.
/// Text comes from PDFKit where available.
public final class PDFPageBook: PageBook, @unchecked Sendable {
    // Unchecked: the CoreGraphics documents and the caches are touched only while `lock` is held, or by the one
    // render that borrowed a document from the pool.

    public let url: URL
    /// The box that makes a page: the crop box (what viewers show) unless asked otherwise.
    public let box: CGPDFBox
    public let metadata: BookMetadata
    public let pageCount: Int
    public let direction: PageDirection?
    /// The file is encrypted; it opened because it needs no password to read or the right one was given.
    public let isEncrypted: Bool
    /// About how many bytes of decoded pictures one document of the pool may hold (see `PDFCatalog.imageBytes`).
    public let imageCacheLimit: Int

    private let password: String?
    private let labels: [PDFCatalog.LabelRange]
    private let lock = NSLock()
    private let directory: CGPDFDocument
    private var geometries: [PDFPageGeometry?]
    private var outlineEntries: [PageOutlineEntry]?
    /// Whether the pages draw text, and whether all of it is a text layer recognized from scans; looked up once.
    private var textFound: (found: Bool, recognized: Bool)?
    private var spare: [PooledDocument] = []
    /// The app is in the background: one spare document at most.
    private var inBackground = false
    /// Memory ran short: one spare document at most until then.
    private var pressedUntil = Date.distantPast
    private var registration: MemoryPressure.Registration?
    #if canImport(UIKit) && !os(watchOS)
    private var observers: [any NSObjectProtocol] = []
    #endif
    #if canImport(PDFKit) && !os(tvOS)
    private let textLayer: PDFTextLayer
    #endif

    /// Documents kept for renders: about as many as pages drawn at once.
    static let poolSize = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 2), 4)
    /// How long the pool stays at one document after a memory warning.
    static let pressureSpell: TimeInterval = 60
    /// Decoded pictures one document may hold, unless asked otherwise: the pool's share of the device's memory (a
    /// 32nd, 64 to 256 MB) split among its documents. A document always keeps the page it drew last, however big,
    /// so the tiles of a zoomed page reuse its pictures; the reader keeps the pages it has drawn itself.
    public static let defaultImageCacheLimit = ProcessMemory.budget(share: 32, lower: 64 << 20, upper: 256 << 20) / poolSize
    /// The largest bitmap a render makes: 16384 x 16384 pixels.
    public static let maxPixels = 16_384 * 16_384

    /// Opens a PDF. An encrypted file opens when it needs no password to read, or with `password`; else it throws
    /// `PageBookError.protected`. A file that is missing or is not a readable PDF throws `.damaged`, one without pages `.empty`.
    public init(url: URL, password: String? = nil, box: CGPDFBox = .cropBox, imageCacheLimit: Int = PDFPageBook.defaultImageCacheLimit) throws {
        let document = try Self.open(url: url, password: password)
        guard document.numberOfPages > 0 else { throw PageBookError.empty }
        self.url = url
        self.box = box
        self.password = password
        self.imageCacheLimit = imageCacheLimit
        directory = document
        isEncrypted = document.isEncrypted
        pageCount = document.numberOfPages
        geometries = Array(repeating: nil, count: pageCount)
        metadata = PDFCatalog.metadata(of: document, fileName: BookFormat.stem(of: url.lastPathComponent))
        direction = PDFCatalog.direction(of: document)
        labels = PDFCatalog.labelRanges(of: document)
        #if canImport(PDFKit) && !os(tvOS)
        textLayer = PDFTextLayer(url: url, password: password)
        #endif
        registration = MemoryPressure.shared.register { [weak self] in self?.relieve() }
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
                self?.setInBackground(true)
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
                self?.setInBackground(false)
            },
        ]
        #endif
    }

    deinit {
        #if canImport(UIKit) && !os(watchOS)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        #endif
    }

    /// The file is a PDF that cannot be read without a password.
    public static func needsPassword(url: URL) -> Bool {
        guard let document = CGPDFDocument(url as CFURL), document.isEncrypted, !document.isUnlocked else { return false }
        return !document.unlockWithPassword("")
    }

    private static func open(url: URL, password: String?) throws -> CGPDFDocument {
        guard let document = CGPDFDocument(url as CFURL) else { throw PageBookError.damaged }
        if document.isEncrypted, !document.isUnlocked, !document.unlockWithPassword("") {
            guard let password, document.unlockWithPassword(password) else { throw PageBookError.protected }
        }
        return document
    }

    // MARK: Pages

    public func pageSize(_ page: Int) -> CGSize {
        geometry(page)?.size ?? .zero
    }

    /// The box, rotation and placement of a page, read once.
    func geometry(_ page: Int) -> PDFPageGeometry? {
        guard page >= 0, page < pageCount else { return nil }
        return lock.withLock {
            if let known = geometries[page] { return known }
            guard let pdfPage = directory.page(at: page + 1) else { return nil }
            let geometry = PDFPageGeometry(page: pdfPage, box: box)
            geometries[page] = geometry
            return geometry
        }
    }

    public func label(ofPage page: Int) -> String? {
        guard page >= 0, page < pageCount else { return nil }
        return PDFCatalog.label(ofPage: page, in: labels)
    }

    public var outline: [PageOutlineEntry] {
        lock.withLock {
            if let outlineEntries { return outlineEntries }
            let entries = PDFCatalog.outline(of: directory).filter { $0.page < pageCount }
            outlineEntries = entries
            return entries
        }
    }

    // MARK: Drawing

    public func render(_ request: PageRenderRequest) throws -> CGImage {
        try Task.checkCancellation()
        guard request.page >= 0, request.page < pageCount else { throw PageBookError.noPage(request.page) }
        let width = request.pixelWidth, height = request.pixelHeight
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, width > 0, height > 0, pixels <= Self.maxPixels, width <= 1 << 20, height <= 1 << 20 else {
            throw PageBookError.unsupported("A page drawn this large")
        }
        var held = try borrow(for: request.page)
        defer { giveBack(held) }
        guard var page = held.document.page(at: request.page + 1) else { throw PageBookError.damaged }
        let pictures = held.pages.contains(request.page) ? 0 : PDFCatalog.imageBytes(page)
        if pictures > 0, !held.pages.isEmpty, held.imageBytes + pictures > imageCacheLimit {
            // The pictures this document holds decoded would grow past the limit: a fresh one draws the page.
            held = try PooledDocument(Self.open(url: url, password: password))
            guard let fresh = held.document.page(at: request.page + 1) else { throw PageBookError.damaged }
            page = fresh
        }
        held.pages.insert(request.page)
        held.imageBytes += pictures
        let geometry = PDFPageGeometry(page: page, box: box)
        guard geometry.size.width > 0, geometry.size.height > 0 else { throw PageBookError.damaged }
        var region = PageRenderRequest.sanitized(request.region) ?? CGRect(origin: .zero, size: geometry.size)
        if region.isNull || region.isInfinite || !region.minX.isFinite || !region.minY.isFinite
            || !region.width.isFinite || !region.height.isFinite || region.width <= 0 || region.height <= 0 {
            region = CGRect(origin: .zero, size: geometry.size)
        }

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw PageBookError.damaged }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        // Page points from the top left of the region to the bitmap's pixels from its bottom left, then the PDF's
        // own space to page points.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / region.width, y: -CGFloat(height) / region.height)
        context.translateBy(x: -region.minX, y: -region.minY)
        context.concatenate(geometry.toPage)
        context.clip(to: geometry.box)
        try Task.checkCancellation()
        context.drawPDFPage(page)
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw PageBookError.damaged }
        return image
    }

    /// A document for one render: a spare one, the one that drew `page` before if it is spare, or the file opened
    /// again when all are busy.
    private func borrow(for page: Int) throws -> PooledDocument {
        let found = lock.withLock { () -> PooledDocument? in
            if let index = spare.lastIndex(where: { $0.pages.contains(page) }) { return spare.remove(at: index) }
            return spare.popLast()
        }
        if let found { return found }
        return try PooledDocument(Self.open(url: url, password: password))
    }

    private func giveBack(_ document: PooledDocument) {
        lock.withLock {
            if spare.count < poolLimit { spare.append(document) }
        }
    }

    /// How many spare documents are kept now; read while `lock` is held.
    private var poolLimit: Int {
        inBackground || Date() < pressedUntil ? 1 : Self.poolSize
    }

    /// Memory ran short: keeps one spare document, and only one for a while.
    func relieve() {
        lock.withLock {
            pressedUntil = Date().addingTimeInterval(Self.pressureSpell)
            if spare.count > 1 { spare.removeLast(spare.count - 1) }
        }
    }

    /// In the background the pool keeps one document at most; back in front it may grow again. The app's own
    /// notifications call it on iOS and iPadOS.
    public func setInBackground(_ background: Bool) {
        lock.withLock {
            inBackground = background
            if background, spare.count > 1 { spare.removeLast(spare.count - 1) }
        }
    }

    /// Lets go of the spare documents and the text read so far, with what CoreGraphics keeps decoded for them
    /// (fonts, pictures): for a memory warning, or when the book goes to the background.
    public func releaseCaches() {
        lock.withLock { spare = [] }
        #if canImport(PDFKit) && !os(tvOS)
        textLayer.releaseCaches()
        #endif
    }

    /// How many documents wait in the pool, for tests.
    var spareCount: Int { lock.withLock { spare.count } }
    /// The decoded pictures the documents in the pool hold, by this book's estimate, for tests.
    var spareImageBytes: [Int] { lock.withLock { spare.map(\.imageBytes) } }

    // MARK: Text

    /// The pages draw text. A few pages through the book are looked at for fonts; a scan without a text layer has
    /// none. Always false where PDFKit is missing (watchOS, and tvOS, whose SDK has it but whose devices do not).
    public var hasText: Bool {
        #if canImport(PDFKit) && !os(tvOS)
        textKind.found
        #else
        false
        #endif
    }

    /// The text the pages draw is all a layer recognized from scans, in the invisible font such layers are set in:
    /// the pages are pictures of print. A layer recognized by other means, in a real font drawn invisibly, is not
    /// told apart.
    public var textIsRecognized: Bool { hasText && textKind.recognized }

    /// The pages draw with real fonts: typeset text, not a scan with a recognized layer. Known on every platform,
    /// also where the text cannot be read out.
    public var isTypeset: Bool {
        let kind = textKind
        return kind.found && !kind.recognized
    }

    /// The fonts a few pages through the book draw with: whether there are any, and whether all of them are a
    /// recognized layer's. When none of those pages has a font, every other page is looked at until one has (a scan
    /// with text on a few pages only): its resources are read, nothing is drawn. Read from the file's own catalogue,
    /// so on every platform.
    private var textKind: (found: Bool, recognized: Bool) {
        lock.withLock {
            if let textFound { return textFound }
            let samples = Set((0..<min(pageCount, 12)).map { $0 * (pageCount - 1) / max(min(pageCount, 12) - 1, 1) })
            var fonts = samples.sorted().flatMap { index in directory.page(at: index + 1).map(PDFCatalog.fontNames) ?? [] }
            if fonts.isEmpty {
                for index in 0..<pageCount where !samples.contains(index) {
                    fonts = directory.page(at: index + 1).map(PDFCatalog.fontNames) ?? []
                    if !fonts.isEmpty { break }
                }
            }
            let kind = (found: !fonts.isEmpty, recognized: !fonts.isEmpty && fonts.allSatisfy(PDFCatalog.isRecognizedTextFont))
            textFound = kind
            return kind
        }
    }

    public func text(ofPage page: Int) throws -> PageText? {
        #if canImport(PDFKit) && !os(tvOS)
        guard let geometry = geometry(page) else { return nil }
        return try textLayer.text(ofPage: page, transform: geometry.toPage)
        #else
        nil
        #endif
    }
}

/// A document of the pool, with the pages it has drawn and the bytes their pictures take decoded, which
/// CoreGraphics keeps until the document goes.
private final class PooledDocument {
    let document: CGPDFDocument
    var pages: Set<Int> = []
    var imageBytes = 0

    init(_ document: CGPDFDocument) { self.document = document }
}

/// Where a PDF page is: its box in the PDF's own space (origin at the bottom left), its rotation, and the
/// transform from that space to page points with the origin at the top left of the page as it is shown.
struct PDFPageGeometry: Sendable, Equatable {
    var box: CGRect
    /// Clockwise, in degrees: 0, 90, 180 or 270.
    var rotation: Int
    /// The page as it is shown, after rotation.
    var size: CGSize
    var toPage: CGAffineTransform

    init(page: CGPDFPage, box kind: CGPDFBox) {
        var box = page.getBoxRect(kind).standardized
        if box.isNull || box.isEmpty { box = page.getBoxRect(.mediaBox).standardized }
        if box.isNull || box.isInfinite { box = .zero }
        self.init(box: box, rotation: Int(page.rotationAngle))
    }

    init(box: CGRect, rotation angle: Int) {
        self.box = box
        let rotation = ((angle % 360 + 360) % 360 + 45) / 90 % 4 * 90
        self.rotation = rotation
        let w = box.width, h = box.height, x = box.minX, y = box.minY
        switch rotation {
        case 90:
            size = CGSize(width: h, height: w)
            toPage = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: -y, ty: -x)
        case 180:
            size = CGSize(width: w, height: h)
            toPage = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w + x, ty: -y)
        case 270:
            size = CGSize(width: h, height: w)
            toPage = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h + y, ty: w + x)
        default:
            size = CGSize(width: w, height: h)
            toPage = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -x, ty: h + y)
        }
    }
}
