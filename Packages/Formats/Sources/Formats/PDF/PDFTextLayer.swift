import CoreGraphics
import Foundation
import ReaderCore

#if canImport(PDFKit) && !os(tvOS)
import PDFKit

/// The text behind a PDF's pages, with where each word is, read through PDFKit. PDFKit's documents are not made to
/// be used from several threads at once, so one document serves every call in turn, and the last pages read are
/// kept: a search, the voice and a selection on the same page ask for it again and again.
final class PDFTextLayer: @unchecked Sendable {
    // PDFKit document state is touched only while `lock` is held; `cache` is thread-safe.
    private let lock = NSLock()
    private let url: URL
    private let password: String?
    private var opened = false
    private var document: PDFDocument?
    private let cache = CostCache<Int, PageText?>(limit: PDFTextLayer.cachedBytes)
    static let cachedBytes = 4 << 20

    init(url: URL, password: String?) {
        self.url = url
        self.password = password
    }

    /// The text of page `index`, its word rectangles carried into page points by `transform`.
    func text(ofPage index: Int, transform: CGAffineTransform) throws -> PageText? {
        try Task.checkCancellation()
        if let found = cache.value(for: index) { return found }
        return lock.withLock {
            if let found = cache.value(for: index) { return found }
            guard let page = openedDocument()?.page(at: index) else { return nil }
            let text = Self.text(of: page, transform: transform)
            let cost = (text?.string.utf16.count ?? 0) * 2 + (text?.words.count ?? 0) * 48 + 64
            cache.set(text, for: index, cost: cost)
            return text
        }
    }

    /// Forgets the pages read so far and closes the document; it opens again on the next call.
    func releaseCaches() {
        cache.removeAll()
        lock.withLock {
            document = nil
            opened = false
        }
    }

    private func openedDocument() -> PDFDocument? {
        if opened { return document }
        opened = true
        guard let document = PDFDocument(url: url) else { return nil }
        if document.isLocked, !document.unlock(withPassword: ""), !(password.map { document.unlock(withPassword: $0) } ?? false) {
            return nil
        }
        self.document = document
        return document
    }

    /// A page's text split into words by spaces and into lines by line breaks or by a word that starts below the
    /// last one, each word with the box around its characters.
    static func text(of page: PDFPage, transform: CGAffineTransform) -> PageText? {
        guard let string = page.string, !string.isEmpty else { return nil }
        var lines: [[(text: String, rect: CGRect)]] = []
        var line: [(text: String, rect: CGRect)] = []
        var word: [UInt16] = []
        var wordStart = 0
        var lastBounds = CGRect.null

        func endLine() {
            if !line.isEmpty { lines.append(line) }
            line = []
            lastBounds = .null
        }
        func endWord(at end: Int) {
            guard !word.isEmpty else { return }
            // The box of the word's characters, asked of a selection of them: `characterBounds(at:)` counts the
            // characters otherwise than `string` does on some pages (it drifts a character or two down every line),
            // while a selection takes the same places as the string.
            var bounds = page.selection(for: NSRange(location: wordStart, length: end - wordStart))?.bounds(for: page) ?? .null
            if bounds.isEmpty { bounds = .null }
            let rect = bounds.isNull ? .zero : bounds.applying(transform).standardized
            // PDFKit does not always put a line break between lines; a word whose middle is outside the height of the
            // one before starts a new line. Measured in the PDF's own space, where lines run across whichever way the
            // page is turned.
            if !line.isEmpty, !lastBounds.isNull, !bounds.isNull, bounds.midY < lastBounds.minY || bounds.midY > lastBounds.maxY {
                endLine()
            }
            line.append((String(decoding: word, as: UTF16.self), rect))
            if !bounds.isNull { lastBounds = bounds }
            word = []
        }

        for (index, unit) in string.utf16.enumerated() {
            switch unit {
            case 0x0A, 0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                endWord(at: index)
                endLine()
            case 0x09, 0x20, 0xA0, 0x1680, 0x2000...0x200B, 0x202F, 0x205F, 0x3000, 0xFEFF:
                endWord(at: index)
            default:
                if word.isEmpty { wordStart = index }
                word.append(unit)
            }
        }
        endWord(at: string.utf16.count)
        endLine()
        return lines.isEmpty ? nil : PageText(lines: lines)
    }
}
#endif
