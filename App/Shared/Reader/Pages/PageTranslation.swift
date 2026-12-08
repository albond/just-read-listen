#if os(iOS) || os(macOS)
import CoreGraphics
import Formats
import Foundation
import NaturalLanguage
import Observation
import os
import ReaderCore
import Translation
import Vision
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Turns texts of one language into another.
nonisolated protocol PageTextTranslator: Sendable {
    /// Translates `texts`, handing each translation to `each` with its index as soon as it is made.
    func translate(_ texts: [String], each: @escaping @Sendable (Int, String) async -> Void) async throws
}

/// Apple's translator on this device, for languages already downloaded: it never asks to download, so it can work
/// away from the screen. The system's download prompt is `PageTranslationModel.download`. One translator serves a
/// pair of languages for the whole book, so the languages' models load once; pages use it one at a time.
actor SystemPageTranslator: PageTextTranslator {
    nonisolated(unsafe) private let session: TranslationSession

    init(source: String, target: String) {
        session = TranslationSession(installedSource: Locale.Language(identifier: source), target: Locale.Language(identifier: target))
    }

    func translate(_ texts: [String], each: @escaping @Sendable (Int, String) async -> Void) async throws {
        let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
        // Each block comes back as soon as it is translated, so the page clears block by block.
        for try await response in session.translate(batch: requests) {
            if let index = response.clientIdentifier.flatMap(Int.init), texts.indices.contains(index) {
                await each(index, response.targetText)
            }
        }
    }
}

#if DEBUG
/// Fixed translations for the UI tests (`-uiTestTranslation fixed`), where the simulator has no translation
/// languages: every text comes back marked, so the pictures show where the translation is drawn.
nonisolated struct FixedPageTranslator: PageTextTranslator {
    func translate(_ texts: [String], each: @escaping @Sendable (Int, String) async -> Void) async throws {
        for (index, text) in texts.enumerated() {
            try await Task.sleep(for: .milliseconds(200))
            await each(index, "Переклад: " + text.lowercased())
        }
    }
}

/// Hands each translation on a pause after the one before (`-uiTestTranslationPace <milliseconds>`), so the UI
/// tests can picture a page whose blocks clear one by one.
nonisolated struct PacedPageTranslator: PageTextTranslator {
    let inner: any PageTextTranslator
    let pace: Duration

    func translate(_ texts: [String], each: @escaping @Sendable (Int, String) async -> Void) async throws {
        let pace = pace
        try await inner.translate(texts) { index, text in
            try? await Task.sleep(for: pace)
            await each(index, text)
        }
    }
}
#endif

/// Finds the text on the picture of a page with Apple's text recognition, and the blocks its translation is
/// written in.
nonisolated enum PageTextFinder {
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "JustReadListen", category: "page-translation")

    /// The longest side of the picture text is looked for in: enough for lettering, small enough to be quick.
    static let side: CGFloat = 2000
    /// The width of the small copy of the picture the blocks are checked against: lines between panels and
    /// balloons stay a pixel or more wide.
    static let pixelsWidth = 800

    /// The lines on a picture. With no language the recognizer finds it itself.
    static func lines(in image: CGImage, language: String?) async throws -> [FoundLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let language {
            request.recognitionLanguages = [Locale.Language(identifier: language)]
        } else {
            request.automaticallyDetectsLanguage = true
        }
        let observations = try await request.perform(on: image)
        return observations.compactMap { observation in
            guard let best = observation.topCandidates(1).first else { return nil }
            // Vision's boxes start at the bottom left; the reader's at the top left.
            let box = observation.boundingBox.cgRect
            return FoundLine(text: best.string, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                             confidence: Double(best.confidence))
        }
    }

    /// The lines on a page's picture, read in two overlapping halves (`PageTiles`): the recognizer misses captions
    /// on a whole page that it finds in a half. When a line runs across the cut between them, the page's middle is
    /// read as well, for that line whole.
    static func pageLines(in image: CGImage, language: String?) async throws -> [FoundLine] {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        // A part of the picture, read: its lines, and the part as cut, which `integral` may have grown a little.
        func read(_ part: CGRect) async throws -> (tile: CGRect, lines: [FoundLine])? {
            try Task.checkCancellation()
            let pixels = CGRect(x: part.minX * width, y: part.minY * height, width: part.width * width,
                                height: part.height * height).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard let piece = image.cropping(to: pixels) else { return nil }
            let tile = CGRect(x: pixels.minX / width, y: pixels.minY / height, width: CGFloat(piece.width) / width, height: CGFloat(piece.height) / height)
            return (tile, try await lines(in: piece, language: language))
        }
        var found: [(tile: CGRect, own: CGRect, lines: [FoundLine])] = []
        for half in PageTiles.halves(width: width, height: height) {
            if let part = try await read(half.tile) { found.append((part.tile, half.own, part.lines)) }
        }
        let middle = PageTiles.cutInHalves(found) ? try await read(PageTiles.middle(width: width, height: height)) : nil
        return PageTiles.merged(found, middle: middle)
    }

    /// The language most of the text is in, as one of `choices`; nil when it can't tell.
    static func language(of lines: [FoundLine], among choices: [String]) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(lines.map(\.text).joined(separator: "\n"))
        guard let found = recognizer.dominantLanguage?.rawValue else { return nil }
        return PageTranslationLanguages.match(found, in: choices)
    }

    /// A small copy of the picture, to find the paper behind the text and the lines drawn between blocks.
    static func pixels(of image: CGImage) -> PagePixels? {
        let width = min(image.width, pixelsWidth)
        let height = max(Int((CGFloat(image.height) * CGFloat(width) / CGFloat(max(image.width, 1))).rounded()), 1)
        let row = width * 4
        var bytes = [UInt8](repeating: 255, count: row * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? PagePixels(width: width, height: height, bytesPerRow: row, bytes: bytes) : nil
    }

    /// Recognizes one page and lays out the blocks of its translation, their translations still empty.
    /// `language` is the text's language, found here when nil (`found` then says which it was). The picture
    /// is let go before this returns. Throws when the work was cancelled.
    static func blocks(page: Int, of book: any PageBook, language: String?, choices: [String],
                       rightToLeft: Bool) async throws -> (blocks: [TranslatedRegion], found: String?) {
        let size = book.pageSize(page)
        let (lines, pixels, found) = try await { () async throws -> ([FoundLine], PagePixels?, String?) in
            let image = try book.render(page: page, fitting: CGSize(width: side, height: side))
            try Task.checkCancellation()
            let lines = try await Self.pageLines(in: image, language: language)
            let source = language ?? Self.language(of: lines, among: choices)
            var read = lines
            if let source { read = try await secondLook(lines, in: image, language: source, page: page) }
            return (read, pixels(of: image), source)
        }()
        try Task.checkCancellation()
        guard let source = found else { return ([], nil) }
        let regions = TextRegions.regions(from: lines, rightToLeft: rightToLeft, joinsWithoutSpaces: TextRegions.joinsWithoutSpaces(source),
                                          pixels: pixels)
        for region in regions {
            log.debug("page \(page): \(region.confidence, format: .fixed(precision: 2)) \(TextRegions.readable(region) ? "read" : "kept", privacy: .public) \(region.text, privacy: .public)")
        }
        let aspect = size.width > 0 ? size.height / size.width : 1
        return (TextRegions.blocks(of: regions, pixels: pixels, pageAspect: aspect), source)
    }

    /// The page's lines with those read badly read again from a crop around each (`SecondLook`): a caption of two
    /// tight rows read as one, a letter left out of a line's box.
    static func secondLook(_ lines: [FoundLine], in image: CGImage, language: String, page: Int) async throws -> [FoundLine] {
        let checks = !TextRegions.joinsWithoutSpaces(language)
        let unknown = await unknownWords(in: lines.map(\.text), language: language, checks: checks)
        let wanted = SecondLook.wanted(lines) { unknown[$0] ?? 0 }
        guard !wanted.isEmpty else { return lines }
        let aspect = CGFloat(image.height) / CGFloat(max(image.width, 1))
        var looks: [(index: Int, crop: CGRect, found: [FoundLine])] = []
        for index in wanted {
            try Task.checkCancellation()
            let crop = SecondLook.crop(around: lines[index].box, pageAspect: aspect)
            let pixels = CGRect(x: crop.minX * CGFloat(image.width), y: crop.minY * CGFloat(image.height),
                                width: crop.width * CGFloat(image.width), height: crop.height * CGFloat(image.height)).integral
            guard let piece = image.cropping(to: pixels) else { continue }
            // Shares of the crop as cut, which `integral` may have grown a little.
            let cut = CGRect(x: pixels.minX / CGFloat(image.width), y: pixels.minY / CGFloat(image.height),
                             width: CGFloat(piece.width) / CGFloat(image.width), height: CGFloat(piece.height) / CGFloat(image.height))
            looks.append((index, cut, try await Self.lines(in: piece, language: language)))
        }
        let found = await unknownWords(in: looks.flatMap { $0.found.map(\.text) }, language: language, checks: checks)
        let improved = SecondLook.improved(lines, looks: looks) { unknown[$0] ?? found[$0] ?? 0 }
        log.debug("page \(page): read again \(wanted.count) lines: \(looks.flatMap { $0.found.map(\.text) }, privacy: .public)")
        return improved
    }

    /// How many words of each text the system's spell checker does not know; none when it is not asked.
    private static func unknownWords(in texts: [String], language: String, checks: Bool) async -> [String: Int] {
        guard checks, !texts.isEmpty else { return [:] }
        return await MainActor.run {
            Dictionary(texts.map { text in (text, TextRegions.unknownWords(text) { WordCheck.isWord($0, language: language) }) },
                       uniquingKeysWith: { first, _ in first })
        }
    }

    /// The work was stopped, not failed: a cancelled task, or Vision's own word for a cancelled request.
    static func cancelled(_ error: any Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        if let vision = error as? VisionError, case .requestCancelled = vision { return true }
        // The same, as the older Vision API reports it.
        let error = error as NSError
        return error.domain == VNErrorDomain && error.code == VNErrorCode.requestCancelled.rawValue
    }
}

/// The system's spell checker, to tell recognized words from letters that make none.
enum WordCheck {
    /// The checker's language for a language code, looked up once.
    private static var languages: [String: String?] = [:]

    /// The word is one the spell checker knows in `language`; true when it has no such language.
    static func isWord(_ word: String, language: String) -> Bool {
        let code = PageTranslationLanguages.family(language).split(separator: "-").first.map(String.init) ?? language
        if languages[code] == nil {
            #if os(macOS)
            let available = NSSpellChecker.shared.availableLanguages
            #else
            let available = UITextChecker.availableLanguages
            #endif
            languages[code] = .some(available.first { $0 == code || $0.hasPrefix(code + "_") || $0.hasPrefix(code + "-") })
        }
        guard let checker = languages[code] ?? nil else { return true }
        #if os(macOS)
        return NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: checker, wrap: false, inSpellDocumentWithTag: 0,
                                                   wordCount: nil).location == NSNotFound
        #else
        return UITextChecker().rangeOfMisspelledWord(in: word, range: NSRange(location: 0, length: (word as NSString).length), startingAt: 0,
                                                     wrap: false, language: checker).location == NSNotFound
        #endif
    }
}

/// The languages the reader can choose from: Apple's translator's, and for the book's text only those Apple's
/// text recognition reads too.
nonisolated enum PageTranslationLanguages {
    /// The languages Apple's translator has, downloaded or not.
    @concurrent static func supported() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    /// Whether Apple's translator has both languages on the device, can download them, or can't translate them.
    @concurrent static func status(from source: String, to target: String) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target))
    }

    /// One code per language and script from the translator's list, regional variants left out where the plain
    /// language is there ("en" for "en-GB"); Chinese keeps its two scripts.
    static func choices(from languages: [Locale.Language]) -> [String] {
        var byKey: [String: String] = [:]
        for language in languages {
            let id = language.minimalIdentifier
            let key = family(id)
            // The plain language, or the shortest regional one; Traditional Chinese as written in Taiwan.
            if id != "zh-TW", let kept = byKey[key], kept == "zh-TW" || kept.count < id.count || (kept.count == id.count && kept < id) { continue }
            byKey[key] = id
        }
        // In the order of their names, as the reader reads them.
        return byKey.values.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    /// A language and its script: "zh-Hant" for "zh-TW", "en" for "en-GB".
    static func family(_ identifier: String) -> String {
        let language = Locale.Language(identifier: identifier)
        let code = language.languageCode?.identifier ?? identifier
        if code == "zh", let script = language.maximalIdentifier.split(separator: "-").dropFirst().first { return "zh-\(script)" }
        return code
    }

    /// The choice that is the same language as `identifier`, if any.
    static func match(_ identifier: String, in choices: [String]) -> String? {
        let wanted = family(identifier)
        return choices.first { family($0) == wanted }
    }

    /// The name of a language in the reader's own language.
    static func name(_ identifier: String) -> String {
        let kind = family(identifier)
        let shown = kind.hasPrefix("zh-") ? kind : (Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier)
        return Locale.current.localizedString(forIdentifier: shown) ?? identifier
    }
}

/// Translation of the text on a book's pictures for the page reader: languages, translator availability and the
/// translated blocks of each page.
@Observable
final class PageTranslationModel {
    /// Where the translation stands for the book's languages.
    enum State: Equatable {
        /// The languages are being looked up.
        case checking
        /// The book's language is not known yet, nor found on a page.
        case noLanguage
        /// Both languages are on the device.
        case ready
        /// The translator has both languages, but they are not downloaded.
        case needsDownload
        /// The translator can't translate between them.
        case unsupported
        /// The book is in the language it would be translated into.
        case sameLanguage
    }

    @ObservationIgnored private weak var pager: PageReaderModel?
    @ObservationIgnored private let settings: AppSettings

    /// Languages the translator has, one per language.
    private(set) var targetChoices: [String] = []
    /// Of those, the ones Apple's text recognition reads.
    private(set) var sourceChoices: [String] = []
    private(set) var state: State = .checking
    /// The book's language found on its pages, for Automatic.
    private(set) var detected: String?
    /// Translated blocks of recent pages.
    private(set) var pages: [Int: [TranslatedRegion]] = [:]
    /// The blocks of the page being translated, each with its translation once it has come (empty before).
    private(set) var arriving: [Int: [TranslatedRegion]] = [:]
    /// Changes whenever what was translated no longer holds (other languages): pages ask again.
    private(set) var generation = 0
    /// Set to show the system's prompt to download the languages (`.translationTask` in the reader).
    var download: TranslationSession.Configuration?

    /// The languages being looked up, once for the book: every check waits for it.
    @ObservationIgnored private var languages: Task<Void, Never>?
    @ObservationIgnored private var recent: [Int] = []
    @ObservationIgnored private var store: PageTranslationStore?
    @ObservationIgnored private var checked: (source: String?, target: String)?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// Pages waiting for the worker, first first.
    @ObservationIgnored private var queue: [Int] = []
    /// The pages on screen when last looked, to tell which way the reader goes.
    @ObservationIgnored private var onScreen: [Int] = []
    /// The pages on screen and the next screen: a page taken for work that is no longer one of them is left.
    @ObservationIgnored private var wanted: [Int] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// The page being recognized, to stop when it leaves the screen.
    @ObservationIgnored private var recognizing: (page: Int, task: Task<(blocks: [TranslatedRegion], found: String?), any Error>)?
    @ObservationIgnored private var translator: (source: String, target: String, translator: any PageTextTranslator)?
    /// Pages recognized but left before they were translated, with their language: translated without being
    /// recognized again when the reader comes back. The oldest go first.
    @ObservationIgnored private var recognized: [(page: Int, blocks: [TranslatedRegion], source: String)] = []
    /// Automatic, with no language named by the book: the pages with text each language was found on while the book's
    /// language is not settled yet, each page once.
    @ObservationIgnored private var sightings: [String: Set<Int>] = [:]
    /// The pages read while the book's language is not settled, a language found on them or not: once they are every
    /// page of the book, the language found on most of them is its language.
    @ObservationIgnored private var unsettledPagesRead: Set<Int> = []
    /// Pages kept in memory: tiny next to the pictures.
    private static let keptPages = 20
    /// A page is translated once it has stayed on screen this long: pages flicked past cost nothing.
    static let settle: Duration = .milliseconds(300)

    init(pager: PageReaderModel, settings: AppSettings) {
        self.pager = pager
        self.settings = settings
    }

    // MARK: Languages

    private func loadLanguages() async {
        if languages == nil {
            languages = Task { await lookUpLanguages() }
        }
        await languages?.value
    }

    private func lookUpLanguages() async {
        let languages = await PageTranslationLanguages.supported()
        let readable = Set(RecognizeTextRequest().supportedRecognitionLanguages.map { PageTranslationLanguages.family($0.minimalIdentifier) })
        let targets = PageTranslationLanguages.choices(from: languages)
        targetChoices = targets
        sourceChoices = targets.filter { readable.contains(PageTranslationLanguages.family($0)) }
    }

    /// The book's language as chosen for it, nil for Automatic.
    var chosenSource: String? { pager?.settings.textLanguage }

    /// What Automatic means for the book: the language its file names, else the one found on its pages.
    var automaticSource: String? {
        if let named = pager?.reader.content?.metadata.language, let match = PageTranslationLanguages.match(named, in: sourceChoices) {
            return match
        }
        return detected
    }

    var source: String? { chosenSource ?? automaticSource }

    /// The language translated into: the reader's choice, else the app's own language, else English.
    var target: String {
        let wanted = settings.translateTo.isEmpty ? (Bundle.main.preferredLocalizations.first ?? "en") : settings.translateTo
        return PageTranslationLanguages.match(wanted, in: targetChoices) ?? PageTranslationLanguages.match("en", in: targetChoices) ?? wanted
    }

    /// The book's "Show translation".
    var isOn: Bool { pager?.settings.translate ?? false }

    /// The translation is drawn over the pages.
    var showing: Bool { isOn && state == .ready }

    /// Pages are recognized: to translate them, or to find the book's language on them.
    var canWork: Bool { isOn && (state == .ready || state == .noLanguage) }

    #if DEBUG
    /// UI tests draw fixed translations, whatever the simulator's translator has.
    nonisolated private static let fixed = UITestMode.isOn && CommandLine.value(after: "-uiTestTranslation") == "fixed"
    /// UI tests may slow the blocks down, to picture them clearing one by one.
    nonisolated private static let pace = UITestMode.isOn ? CommandLine.value(after: "-uiTestTranslationPace").flatMap(Int.init) : nil
    #else
    nonisolated private static let fixed = false
    #endif

    /// Looks up the languages again: after "Show translation" is switched on, a choice, a download, or the book's
    /// language found. Nothing is looked up while "Show translation" is off.
    func recheck() async {
        guard isOn else {
            stopWork()
            wanted = []
            return
        }
        await loadLanguages()
        let source = source, target = target
        if checked.map({ $0.source != source || $0.target != target }) ?? true {
            forgetPages()
            checked = (source, target)
        }
        guard !targetChoices.isEmpty || Self.fixed else {
            state = .checking
            return
        }
        guard let source else {
            state = .noLanguage
            return
        }
        if PageTranslationLanguages.family(source) == PageTranslationLanguages.family(target) {
            state = .sameLanguage
            return
        }
        if Self.fixed {
            if state != .ready { generation += 1 }
            state = .ready
            return
        }
        let status = await PageTranslationLanguages.status(from: source, to: target)
        // A newer choice may have come in meanwhile; it checks itself.
        guard source == self.source, target == self.target else { return }
        let was = state
        state = switch status {
        case .installed: .ready
        case .supported: .needsDownload
        default: .unsupported
        }
        if was != .ready, state == .ready { generation += 1 }
    }

    /// Shows the system's prompt to download the book's languages.
    func requestDownload() {
        guard let source else { return }
        let target = Locale.Language(identifier: target), from = Locale.Language(identifier: source)
        if var asked = download, asked.source == from, asked.target == target {
            asked.invalidate()
            download = asked
        } else {
            download = TranslationSession.Configuration(source: from, target: target)
        }
    }

    // MARK: Pages

    /// The blocks of a page as they are drawn: finished, or veiled while their translations come in.
    func blocks(on page: Int) -> (blocks: [TranslatedRegion], arriving: Bool)? {
        guard showing else { return nil }
        if let made = pages[page] { return (made, false) }
        if let coming = arriving[page] { return (coming, true) }
        return nil
    }

    /// The pages on screen now: those still queued from the screen before are dropped at once; once these have
    /// stayed a moment they are translated, then the next screen in the direction of reading. Called in a task
    /// that is cancelled when the screen changes.
    func show(_ visible: [Int]) async {
        guard isOn else {
            stopWork()
            wanted = []
            return
        }
        if languages == nil || checked == nil { await recheck() }
        queue.removeAll { !visible.contains($0) }
        wanted.removeAll { !visible.contains($0) }
        if let recognizing, !visible.contains(recognizing.page) { recognizing.task.cancel() }
        PageTextFinder.log.debug("screen \(visible, privacy: .public): \(String(describing: self.state), privacy: .public)")
        guard state == .ready || state == .noLanguage, !visible.isEmpty else { return }
        try? await Task.sleep(for: Self.settle)
        guard !Task.isCancelled, isOn else { return }
        let backward = (visible.min() ?? 0) < (onScreen.min() ?? 0)
        onScreen = visible
        var wanted = visible
        // The next screen is ready before it is turned to, unless the device saves energy or runs hot.
        let info = ProcessInfo.processInfo
        // While the book's language is not settled the next screen is read too, so it settles without a turn.
        if state == .ready || state == .noLanguage, !info.isLowPowerModeEnabled,
           info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
           let count = pager?.count {
            let span = visible.count
            let ahead = backward ? Array(((visible.min() ?? 0) - span)..<(visible.min() ?? 0))
                : Array(((visible.max() ?? 0) + 1)...((visible.max() ?? 0) + span))
            wanted += ahead.filter { (0..<count).contains($0) }
        }
        self.wanted = wanted
        queue = wanted.filter { pages[$0] == nil && arriving[$0] == nil && recognizing?.page != $0 }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                // The pages of the screen are recognized first, so every block on it is veiled at once, then
                // translated; the next screen after.
                let batch = self.queue.filter { self.onScreen.contains($0) }.isEmpty ? [self.queue[0]]
                    : self.queue.filter { self.onScreen.contains($0) }
                self.queue.removeAll { batch.contains($0) }
                var found: [(page: Int, blocks: [TranslatedRegion], source: String)] = []
                // A page the reader has left meanwhile is left too: not recognized, or not translated once it was
                // (its veil goes). A translation under way is finished and kept.
                for page in batch where self.wanted.contains(page) && self.pages[page] == nil && self.arriving[page] == nil {
                    if let made = await self.recognize(page) { found.append(made) }
                }
                for made in found {
                    guard self.wanted.contains(made.page) else {
                        PageTextFinder.log.debug("page \(made.page): left before it was translated, its blocks kept")
                        self.arriving[made.page] = nil
                        self.recognized.removeAll { $0.page == made.page }
                        self.recognized.append(made)
                        if self.recognized.count > Self.keptPages { self.recognized.removeFirst() }
                        continue
                    }
                    await self.translate(made.blocks, on: made.page, from: made.source)
                }
            }
            self?.worker = nil
        }
    }

    /// Recognizes one page and veils its blocks, unless it was translated before; nil when there is nothing to
    /// translate on it. Recognition stops when the page leaves the screen.
    private func recognize(_ page: Int) async -> (page: Int, blocks: [TranslatedRegion], source: String)? {
        guard let pager, isOn else { return nil }
        if let kept = keptStore()?.pages[page] {
            keep(kept, for: page)
            return nil
        }
        if let index = recognized.firstIndex(where: { $0.page == page }) {
            // Read while the book's language is not settled, and it still is not: the page has told what it can.
            guard source != nil else { return nil }
            let made = recognized.remove(at: index)
            if made.source == source, showing {
                guard !made.blocks.isEmpty else {
                    keep([], for: page)
                    storePage([], page)
                    return nil
                }
                arriving[page] = made.blocks
                return made
            }
        }
        let language = source, book = pager.pages, rightToLeft = pager.rightToLeft, choices = sourceChoices
        let task = Task.detached(priority: .userInitiated) {
            try await PageTextFinder.blocks(page: page, of: book, language: language, choices: choices, rightToLeft: rightToLeft)
        }
        recognizing = (page, task)
        let found: (blocks: [TranslatedRegion], found: String?)
        do {
            found = try await task.value
            recognizing = nil
        } catch {
            recognizing = nil
            if PageTextFinder.cancelled(error) {
                PageTextFinder.log.debug("page \(page): recognition stopped, the page left the screen")
            } else {
                PageTextFinder.log.error("page \(page): not recognized: \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
        // Automatic, with no language named by the book: the book's language is settled by the pages read
        // (`PageBookLanguage.settled`), never by what one page says (a cover lettered in another script). Until then each
        // page is read finding its language itself, as this one was, and kept with it: once that language is settled the
        // page is translated without being read again.
        if language == nil {
            unsettledPagesRead.insert(page)
            let everyPageRead = unsettledPagesRead.count >= pager.count
            if let detectedHere = found.found {
                sightings[detectedHere, default: []].insert(page)
            } else {
                PageTextFinder.log.info("page \(page): no language found")
            }
            guard let settled = PageBookLanguage.settled(sightings.mapValues(\.count), everyPageRead: everyPageRead) else {
                if let detectedHere = found.found {
                    PageTextFinder.log.info("page \(page): \(detectedHere, privacy: .public) found, the book's language not settled yet")
                    recognized.removeAll { $0.page == page }
                    recognized.append((page, Self.words(found.blocks, language: detectedHere, page: page), detectedHere))
                    if recognized.count > Self.keptPages { recognized.removeFirst() }
                }
                return nil
            }
            detected = settled
            await recheck()
        }
        guard showing, let source = self.source, found.found == source else { return nil }
        let blocks = Self.words(found.blocks, language: source, page: page)
        guard !blocks.isEmpty else {
            keep([], for: page)
            storePage([], page)
            return nil
        }
        arriving[page] = blocks
        return (page, blocks, source)
    }

    /// The blocks that read as words: letters read with confidence that make no words (cut at a panel's edge) keep
    /// their original.
    private static func words(_ blocks: [TranslatedRegion], language: String, page: Int) -> [TranslatedRegion] {
        guard !TextRegions.joinsWithoutSpaces(language) else { return blocks }
        return blocks.filter { block in
            let reads = TextRegions.looksLikeWords(block.original) { WordCheck.isWord($0, language: language) }
            if !reads { PageTextFinder.log.debug("page \(page): kept, not words: \(block.original, privacy: .public)") }
            return reads
        }
    }

    /// Translates the veiled blocks of a page, each clearing as its translation comes. Always finished and kept:
    /// Apple's translator can't be stopped, and a page read again is ready at once.
    private func translate(_ blocks: [TranslatedRegion], on page: Int, from source: String) async {
        let target = target
        guard source == self.source, arriving[page] != nil else { return }
        let translator = translator(from: source, to: target)
        do {
            // Capitals go in sentence case, and come back in capitals.
            let prepared = blocks.map { TranslationCase.prepared($0.original) }
            try await translator.translate(prepared.map(\.text)) { [weak self] index, text in
                let lettered = TranslationCase.lettered(text, capitals: prepared.indices.contains(index) && prepared[index].capitals)
                await self?.arrived(lettered, at: index, on: page, source: source, target: target)
            }
        } catch {
            PageTextFinder.log.error("page \(page): not translated: \(error.localizedDescription, privacy: .public)")
            arriving[page] = nil
            return
        }
        guard var made = arriving[page], source == self.source, target == self.target else { return }
        arriving[page] = nil
        // A block the translator gave nothing for keeps its original.
        for index in made.indices where made[index].translation.isEmpty { made[index].translation = made[index].original }
        PageTextFinder.log.info("page \(page): \(made.count) blocks translated")
        keep(made, for: page)
        storePage(made, page)
    }

    private func arrived(_ text: String, at index: Int, on page: Int, source: String, target: String) {
        guard source == self.source, target == self.target, arriving[page]?.indices.contains(index) == true else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        arriving[page]?[index].translation = text.isEmpty ? (arriving[page]?[index].original ?? "") : text
    }

    /// One translator for the book's languages, made again when they change.
    private func translator(from source: String, to target: String) -> any PageTextTranslator {
        if let translator, translator.source == source, translator.target == target { return translator.translator }
        var made: any PageTextTranslator = SystemPageTranslator(source: source, target: target)
        #if DEBUG
        if Self.fixed { made = FixedPageTranslator() }
        if let pace = Self.pace { made = PacedPageTranslator(inner: made, pace: .milliseconds(pace)) }
        #endif
        translator = (source, target, made)
        return made
    }

    private func keep(_ regions: [TranslatedRegion], for page: Int) {
        pages[page] = regions
        touch(page)
        while recent.count > Self.keptPages {
            pages[recent.removeFirst()] = nil
        }
    }

    private func touch(_ page: Int) {
        recent.removeAll { $0 == page }
        recent.append(page)
    }

    /// Nothing more is started: the queue is emptied and a recognition under way stopped. A translation under way
    /// finishes on its own.
    func stopWork() {
        queue = []
        recognizing?.task.cancel()
    }

    private func forgetPages() {
        stopWork()
        translator = nil
        arriving = [:]
        // Pages recognized keep the language they were read in, and are used only for it: a page read while the book's
        // language was not settled is translated without being read again once it is.
        pages = [:]
        recent = []
        store = nil
        generation += 1
    }

    /// Lets go of the translations kept in memory, after a memory warning; the file in Caches still has them.
    func purge() {
        pages = [:]
        recognized = []
        recent = []
        store = nil
    }

    // MARK: Caches

    /// The files the kept pages were counted in: pages hidden at a file's start or end move every page number after
    /// them, so they are part of it (left out where none are hidden, as files were kept before).
    private var fileKey: String {
        (pager?.reader.book?.files ?? []).map { file in
            let hidden = file.hiddenLeading != 0 || file.hiddenTrailing != 0 ? ":\(file.hiddenLeading):\(file.hiddenTrailing)" : ""
            return "\(file.id.uuidString):\(file.byteCount)\(hidden)"
        }.joined(separator: ",")
    }

    private static var system: String { ProcessInfo.processInfo.operatingSystemVersionString }

    private var storeURL: URL? {
        guard let id = pager?.reader.bookID, let source else { return nil }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PageTranslations", isDirectory: true)
        return folder.appendingPathComponent("\(id.uuidString)-\(source)-\(target).json")
    }

    private func keptStore() -> PageTranslationStore? {
        if let store { return store }
        guard let url = storeURL, let source else { return nil }
        let made = (try? Data(contentsOf: url)).flatMap {
            PageTranslationStore.read($0, files: fileKey, source: source, target: target, system: Self.system)
        } ?? PageTranslationStore(files: fileKey, source: source, target: target, system: Self.system)
        store = made
        return made
    }

    private func storePage(_ regions: [TranslatedRegion], _ page: Int) {
        guard var kept = keptStore(), let url = storeURL else { return }
        kept.pages[page] = regions
        store = kept
        let previous = saving
        saving = Task.detached(priority: .background) {
            await previous?.value
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? kept.encoded()?.write(to: url, options: .atomic)
        }
    }
}
#endif
