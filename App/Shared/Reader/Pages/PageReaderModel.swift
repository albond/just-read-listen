import Formats
import Library
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// A book of fixed pages on the screen: which pages are shown, how they are fitted and cut, and what is drawn
/// ahead. The place in the book goes through the `ReaderModel` like any other book's (every page is a chapter
/// there), so bookmarks, search, the voice, the status line and the shelf's percent work as they do for text.
@Observable
final class PageReaderModel {
    let reader: ReaderModel
    let pages: CombinedPages
    let renderer: PageRenderer
    private let store: LibraryStore
    let defaults: PageDefaults

    /// The size of every page in points, read once when the book opens.
    private(set) var sizes: [CGSize] = []
    /// Pages that are two printed pages in one picture.
    private(set) var wide: [Bool] = []
    /// How many pages are wide: most of them, and the book opens turning pages; few, and it opens scrolled.
    private(set) var wideCount = 0
    private(set) var ready = false
    /// The book has text behind its pages: search, highlights and the voice work.
    private(set) var hasText = false
    private(set) var outline: [PageOutlineEntry] = []
    /// Every file is a comic: pictures only, never drawn in the theme's colours.
    let isComic: Bool
    /// The pages are typeset text (a PDF that draws with real fonts, not a scan), also where the text cannot be read
    /// out: they take the theme's colours by default.
    private(set) var isTypeset = false
    /// The reader theme's paper and ink as they look now, set by the view; pages take them when they match the
    /// theme (`tone`).
    var themeTone: PageTone?

    /// The room the pages have on screen, in points.
    var viewport: CGSize = .zero
    /// How far down the top of the screen the sensor housing reaches: a page placed at its top starts below it.
    @ObservationIgnored var topInset: CGFloat = 0
    /// The first page of the screen being read.
    private(set) var page = 0
    /// How far down the page the top of the screen is, in the vertical column. Turning pages, one half when the
    /// screen shows the second half of a wide page read split in one column (`PageFaces.place`), else 0.
    private(set) var within: Double = 0
    /// Two columns in this window's situation, as the text of a reflowing book has them (set by the view).
    var situationColumns = 1
    /// The room kept on each side of the scrolled column: the reader's margins (set by the view).
    var sideMargin: CGFloat = 0
    /// Changes when pictures drawn ahead are ready: the backs of turning sheets are printed again from them.
    private(set) var aheadToken = 0
    /// Changes on every jump that is not a turn by hand: a find, the contents, the scroll bar, the voice. The
    /// column scrolls there; a zoomed page goes back to its fitted size.
    private(set) var jumpToken = 0
    /// Turn to animate on a jump: +1 or -1 for a neighbouring screen, 0 for none.
    @ObservationIgnored private(set) var jumpDirection = 0

    /// Where the blank margin of each page ends: the printed part as a share of the page.
    private(set) var crops: [Int: CGRect] = [:]
    /// The text of pages near the one on screen.
    private(set) var texts: [Int: PageText] = [:]
    @ObservationIgnored private var textOrder: [Int] = []
    @ObservationIgnored private var loadingText: Set<Int> = []
    @ObservationIgnored private var measuring: Set<Int> = []
    @ObservationIgnored private var ahead: Task<Void, Never>?
    @ObservationIgnored private var commitTask: Task<Void, Never>?

    /// The zoom and move of the screen being turned, as the pager shows it now, so a point of the screen can be
    /// found on its page.
    @ObservationIgnored var shownZoom: CGFloat = 1
    @ObservationIgnored var shownPan: CGSize = .zero
    /// The vertical column as it is shown now: how far it is scrolled down and sideways, and its zoom.
    @ObservationIgnored var columnTop: CGFloat = 0
    @ObservationIgnored var columnLeft: CGFloat = 0
    @ObservationIgnored var columnZoom: CGFloat = 1
    /// The place at the bottom of the column's screen, and whether the end of the book is in sight there.
    @ObservationIgnored private var columnEnd: (page: Int, within: Double)?
    @ObservationIgnored private var columnAtEnd = false

    /// A part of a page to bring into sight (a find, the sentence the voice reads), in page points; it changes
    /// with `focusToken`, and the pager or the column moves to it when it is out of sight.
    @ObservationIgnored private(set) var focus: (page: Int, rect: CGRect)?
    private(set) var focusToken = 0

    /// Bytes of pictures kept: less on a phone and on Apple TV, where memory is tighter.
    static var cacheBytes: Int {
        #if os(tvOS)
        120 << 20
        #elseif os(iOS) || os(visionOS)
        UIDevice.current.userInterfaceIdiom == .phone ? 120 << 20 : 250 << 20
        #else
        250 << 20
        #endif
    }

    init(reader: ReaderModel, pages: CombinedPages, store: LibraryStore, defaults: PageDefaults = .shared) {
        self.reader = reader
        self.pages = pages
        self.store = store
        self.defaults = defaults
        renderer = PageRenderer(book: pages, byteLimit: Self.cacheBytes)
        isComic = reader.book?.isComic ?? false
        language = pages.metadata.language
        takeReaderPlace()
        // The reader model asks these pages what is on the screen (bookmarks, the place told).
        reader.pageScreen = self
    }

    /// The reader model's place: its page, and how far down that page the place it showed last is (the saved
    /// place, another device's, a bookmark).
    private func takeReaderPlace() {
        page = min(max(reader.chapter, 0), max(pages.pageCount - 1, 0))
        within = reader.withinPage ?? 0
    }

    /// Pages whose sizes are read past the place before the book shows, so the screens around it have their own.
    private static let sizesAhead = 8
    /// How many pages, from the first, have their own size read; the rest take the last one's until they are.
    @ObservationIgnored private var knownSizes = 0
    /// Changes when the sizes of the pages past those read first come in: the screens are laid out again.
    private(set) var sizesVersion = 0
    /// The place at the top of the column just before those sizes came in, as it was laid out then: the pages above it
    /// may change height, and the column stays at it (`PageColumn`).
    @ObservationIgnored private(set) var columnPlaceBeforeSizes: (page: Int, within: Double)?

    /// Reads the sizes of the pages away from the main thread; until then the reader shows a spinner.
    func load() async {
        let pages = pages, count = pages.pageCount
        if !ready {
            let place = min(max(reader.chapter, 0), max(count - 1, 0)), enough = place + Self.sizesAhead
            let chosen = settings.mode != nil
            let work = Task.detached(priority: .userInitiated) { () -> ([CGSize], [Bool], Bool, [PageOutlineEntry], Bool)? in
                var sizes: [CGSize] = [], wide: [Bool] = []
                sizes.reserveCapacity(count)
                wide.reserveCapacity(count)
                var wideCount = 0
                for page in 0..<count {
                    if Task.isCancelled { return nil }
                    sizes.append(pages.pageSize(page))
                    let isWide = pages.isSpread(page)
                    wide.append(isWide)
                    if isWide { wideCount += 1 }
                    if page >= enough, chosen || PageMode.automatic(wide: wideCount, tall: wide.count - wideCount, of: count) != nil { break }
                }
                return (sizes, wide, pages.hasText, pages.outline, pages.isTypeset)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let found = result, !Task.isCancelled else { return }
            takeSizes(found.0, wide: found.1)
            hasText = found.2
            outline = found.3
            isTypeset = found.4
            // The reader model may have opened its place meanwhile: the pages start there.
            takeReaderPlace()
            ready = true
            // Opening the book is not reading: the place stays as it was saved.
            commit(byReader: false)
        }
        let from = knownSizes
        guard from < count else { return }
        let rest = Task.detached(priority: .utility) { () -> ([CGSize], [Bool])? in
            var sizes: [CGSize] = [], wide: [Bool] = []
            sizes.reserveCapacity(count - from)
            wide.reserveCapacity(count - from)
            for page in from..<count {
                if Task.isCancelled { return nil }
                sizes.append(pages.pageSize(page))
                wide.append(pages.isSpread(page))
            }
            return (sizes, wide)
        }
        let result = await withTaskCancellationHandler { await rest.value } onCancel: { rest.cancel() }
        guard let found = result, !Task.isCancelled, knownSizes == from else { return }
        columnPlaceBeforeSizes = ready && vertical ? strip(zoom: columnZoom).place(at: columnTop) : nil
        takeSizes(Array(sizes.prefix(from)) + found.0, wide: Array(wide.prefix(from)) + found.1)
        sizesVersion += 1
    }

    /// Takes the sizes of the first pages; the pages not read yet take the last one's, and count as tall.
    private func takeSizes(_ known: [CGSize], wide knownWide: [Bool]) {
        let count = pages.pageCount
        knownSizes = known.count
        let filler = known.last ?? .zero
        sizes = known + Array(repeating: filler, count: max(count - known.count, 0))
        wide = knownWide + Array(repeating: false, count: max(count - knownWide.count, 0))
        wideCount = knownWide.reduce(0) { $0 + ($1 ? 1 : 0) }
    }

    var count: Int { pages.pageCount }

    // MARK: Settings

    /// The book's settings with what it leaves open filled from its series, the file, the language it is written in
    /// and the app, as this build reads them (an older build's vertical direction is the Scroll mode).
    var settings: PageSettings { defaults.resolved(for: reader.book, hint: pages.direction, language: language) }
    /// The language the book names, which says its reading direction where nothing else does. Read once: the
    /// metadata is parsed from the file on every ask, and the settings are resolved many times a frame.
    let language: String?
    /// Left to right or right to left; never vertical, which is a mode now.
    var direction: PageDirection { settings.direction == .rightToLeft ? .rightToLeft : .leftToRight }
    /// Pages or Scroll: as chosen, else pages that turn for a book of mostly wide pages, a column for the rest.
    var mode: PageMode { settings.mode ?? PageMode.automatic(widePages: wideCount, of: wide.count) }
    var cropping: Bool { settings.cropsMargins(text: printsText, narrow: narrow) }
    /// The pages are drawn in the theme's paper and ink ("Match theme"); never a comic's.
    var matchesTheme: Bool { settings.matchesTheme(typeset: isTypeset, comic: isComic) }
    /// The colours pages are drawn in: the theme's while they match it, else nil for the page's own.
    var tone: PageTone? { matchesTheme ? themeTone : nil }
    /// The pages are print with text, typeset or a scan with a text layer (a DjVu book, a PDF scan): on a narrow
    /// screen their margins are cut by default. Never a comic.
    var printsText: Bool { !isComic && (isTypeset || hasText) }
    /// The room for pages is narrow (a phone, a slim window), so pages of text have their margins cut by default.
    var narrow: Bool {
        let short = min(viewport.width, viewport.height)
        return short > 0 && Double(short) < PageSettings.narrowWidth
    }
    var rightToLeft: Bool { direction == .rightToLeft }
    /// The pages scroll down one column (the Scroll mode).
    var vertical: Bool { mode == .scroll }
    /// The book has wide pages, which may be read split in halves.
    var hasWidePages: Bool { wideCount > 0 }
    /// Wide pages are read as their two halves.
    var split: Bool { settings.split ?? true }

    /// Changes one setting of this book. The same page stays on screen, and the same half of a wide page read
    /// split; Scroll starts at the top of the page, and Pages from the column turns to the half its place is in.
    func change(_ edit: (inout PageSettings) -> Void) {
        var own = reader.book?.pageSettings ?? PageSettings()
        let before = mode
        edit(&own)
        let place = page, height = within
        store.setPageSettings(own, for: reader.bookID)
        jump(to: place, within: mode == .scroll && before != .scroll ? 0 : height, animated: false)
    }

    /// Keeps this book's settings, as they are now, for every book of its series.
    func applyToSeries() {
        guard let series = reader.book?.series, !series.isEmpty else { return }
        defaults.setSettings(seriesSettings, forSeries: series)
    }

    /// The settings `applyToSeries` keeps (`PageSettings.forSeries`).
    private var seriesSettings: PageSettings {
        PageSettings.forSeries(shown: settings, own: reader.book?.pageSettings, series: defaults.settings(forSeries: reader.book?.series))
    }

    /// The series already keeps the settings this book shows.
    var seriesUsesTheseSettings: Bool {
        guard let series = seriesName, let kept = defaults.settings(forSeries: series) else { return false }
        return kept == seriesSettings
    }

    /// What a setting would be if the book did not choose it itself: the series', the file's, the language's, the app's.
    func automatic<T>(_ key: WritableKeyPath<PageSettings, T?>) -> PageSettings {
        var own = (reader.book?.pageSettings ?? PageSettings()).current
        own[keyPath: key] = nil
        return PageSettings.resolved(book: own, series: defaults.settings(forSeries: reader.book?.series), hint: pages.direction,
                                     language: language, app: defaults.app)
    }

    /// What Automatic means for this book now: the mode, the direction. Nil while the pages read so far leave the mode
    /// open, before the sizes of the rest come in.
    var automaticMode: PageMode? {
        if let mode = automatic(\.mode).mode { return mode }
        _ = sizesVersion
        guard knownSizes < count else { return PageMode.automatic(widePages: wideCount, of: wide.count) }
        return PageMode.automatic(wide: wideCount, tall: knownSizes - wideCount, of: count)
    }
    var automaticDirection: PageDirection { automatic(\.direction).direction == .rightToLeft ? .rightToLeft : .leftToRight }

    /// The direction this book chose itself, nil for Automatic.
    var chosenDirection: PageDirection? { reader.book?.pageSettings?.current.direction }

    /// Whether margins would be cut, and pages take the theme's colours, if the book did not choose: what
    /// Automatic means for this book on this screen.
    var automaticCropping: Bool { automatic(\.cropMargins).cropsMargins(text: printsText, narrow: narrow) }
    var automaticMatch: Bool { automatic(\.matchTheme).matchesTheme(typeset: isTypeset, comic: isComic) }

    var seriesName: String? { reader.book?.series.flatMap { $0.isEmpty ? nil : $0 } }

    /// What this book's content can do, for the reader's actions (`ReaderAction.applies(to:)`): pages that are
    /// pictures, text when they carry it, wide pages, paper that takes the theme's colours, a translation, a series.
    var capabilities: ReaderCapabilities {
        var content: ReaderCapabilities = [.pictures]
        if hasText { content.insert(.text) }
        if hasWidePages { content.insert(.widePages) }
        if !isComic { content.insert(.themedPages) }
        if translates { content.insert(.translatable) }
        if seriesName != nil { content.insert(.series) }
        return content
    }

    /// Whether the pages can be translated here (`translation`), without making the translation. Every page is a
    /// picture the translation reads, typeset text included.
    var translates: Bool {
        #if os(iOS) || os(macOS)
        Features.shared.isOn(.pageTranslation) && ready && appSettings != nil
        #else
        false
        #endif
    }

    // MARK: Translation

    /// The app's settings, given by the reader's view: the translation reads the language to translate into.
    @ObservationIgnored var appSettings: AppSettings?

    #if os(iOS) || os(macOS)
    @ObservationIgnored private var madeTranslation: PageTranslationModel?

    /// The translation of the text on the pictures: made the first time it is asked for, only while
    /// Settings › Features has it on. It reads the text off the page's picture, so it works on any page: a comic, a
    /// scan, and typeset text alike.
    var translation: PageTranslationModel? {
        guard Features.shared.isOn(.pageTranslation) else {
            // Switched off with the book open: the translation and the translator it holds go.
            madeTranslation?.stopWork()
            madeTranslation = nil
            return nil
        }
        guard ready, let appSettings else { return nil }
        if let madeTranslation { return madeTranslation }
        let made = PageTranslationModel(pager: self, settings: appSettings)
        madeTranslation = made
        return made
    }
    #endif

    // MARK: Screens

    /// The columns pages turn in: as chosen for the book, else as the window's shape has them (`situationColumns`:
    /// two in a window wider than tall). The column that scrolls is one.
    var columns: Int {
        guard !vertical else { return 1 }
        switch settings.spread ?? .automatic {
        case .single: return 1
        case .double: return 2
        case .automatic: return situationColumns == 2 ? 2 : 1
        }
    }

    /// Two pages share the screen.
    var twoUp: Bool { columns == 2 }

    @ObservationIgnored private var facesCache: (key: [Int], faces: PageFaces)?
    /// The pages laid out for turning: whole pages and halves of wide pages, one or two to a screen.
    var faces: PageFaces {
        let key = [count, columns, split ? 1 : 0, (settings.coverAlone ?? true) ? 1 : 0, rightToLeft ? 1 : 0, ready ? 1 : 0, sizesVersion]
        if let facesCache, facesCache.key == key { return facesCache.faces }
        let wide = wide
        let made = PageFaces(pageCount: count, columns: columns, split: split, coverAlone: settings.coverAlone ?? true,
                             rightToLeft: rightToLeft) { wide[safe: $0] ?? false }
        facesCache = (key, made)
        return made
    }

    /// The first face of the screen being read, turning pages: where the place (`page`, `within`) stands now.
    var slot: Int { faces.screen(page: page, within: within) }
    /// The pages on screen, in reading order.
    var shownPages: [Int] {
        guard !vertical else { return [page] }
        let shown = faces.pages(from: slot)
        return shown.isEmpty ? [page] : shown
    }

    /// The name of a page as the book gives it, else its number.
    func name(of page: Int) -> String { pages.name(ofPage: page) }

    /// What the screen shows, for the status: "12" or "12–13".
    var shownName: String {
        let shown = shownPages
        guard let first = shown.first else { return "" }
        if shown.count > 1, let last = shown.last { return "\(name(of: first))–\(name(of: last))" }
        return name(of: first)
    }

    // MARK: Moving

    /// Turns to the next screen (+1) or the one before (-1) in reading order. False at either end.
    @discardableResult
    func turn(_ step: Int) -> Bool {
        guard !vertical, canTurn(step) else { return false }
        let all = faces
        let place = all.place(of: slot + step * all.step)
        page = place.page
        within = place.within
        commit()
        return true
    }

    func canTurn(_ step: Int) -> Bool {
        let all = faces
        let target = slot + step * all.step
        return target >= 0 && target < all.count && !all.shown(from: target).isEmpty
    }

    /// Goes to a page from elsewhere: the contents, the scroll bar, a find, a bookmark. `byReader` false for a move
    /// the reader did not make (the voice), which does not stop the screen from following the voice.
    func jump(to target: Int, within: Double = 0, animated: Bool = true, byReader: Bool = true) {
        guard count > 0 else { return }
        let target = min(max(target, 0), count - 1)
        if vertical {
            jumpDirection = 0
            page = target
            self.within = within
        } else {
            let all = faces
            let from = slot
            let to = all.screen(page: target, within: within)
            jumpDirection = animated && abs(to - from) == all.step ? (to - from) / all.step : 0
            let place = all.place(of: to)
            page = place.page
            self.within = place.within
        }
        jumpToken += 1
        commit(byReader: byReader)
    }

    /// The column scrolled: a page and how far down it the top of the screen is, the place at the bottom of the
    /// screen, and whether the end of the book is in sight.
    func scrolled(to page: Int, within: Double, end: (page: Int, within: Double), atEnd: Bool) {
        let changed = page != self.page
        self.page = page
        self.within = within
        columnEnd = end
        columnAtEnd = atEnd
        reader.withinPage = within
        if changed {
            commit()
        } else {
            reader.note(topBlock: 0)
            noteColumnEnd(of: page)
        }
        reader.noteBookEnd(atEnd)
    }

    /// Waits until the place on screen is the reader model's place, after a turn or a jump.
    func settle() async {
        while let task = commitTask {
            await task.value
            if task == commitTask { return }
        }
    }

    /// The reader moved to another page elsewhere (contents, search, bookmarks, another device's place): the screen
    /// follows when that page is not on it already, in the column to the same height on it, and the find being
    /// shown comes into sight on it. Whoever moved the reader counted it as reading or not; the follow does not.
    func followReader() {
        let target = reader.chapter
        guard ready else { return }
        let height = reader.withinPage ?? 0
        // Turning pages, the same page in another half (a place from another device) is another screen too.
        let moved = vertical ? target != page || abs(height - within) > 0.0005 : faces.screen(page: target, within: height) != slot
        if moved {
            jump(to: target, within: height, byReader: false)
        }
        let search = reader.search.paint
        if let current = search.current, let find = search.marks.first(where: { $0.id == current }), find.chapter == target {
            reveal(find)
        }
    }

    /// The voice moved on: the page it reads comes to the screen, and the sentence it reads into sight on it.
    func followVoice() {
        let target = reader.followPlace.chapter
        guard ready else { return }
        if !shownPages.contains(target) { jump(to: target, byReader: false) }
        if let spoken = reader.narrator.currentMark, spoken.chapter == target { reveal(spoken) }
    }

    /// The current find of the search comes into sight when it is on a page on screen: a zoomed page moves to it.
    /// A find on the page already shown moves nothing else (`ReaderModel.go(to:wholeParagraph:)`), so the screen is
    /// told here.
    func revealFind() {
        guard ready else { return }
        let search = reader.search.paint
        if let current = search.current, let find = search.marks.first(where: { $0.id == current }), shownPages.contains(find.chapter) {
            reveal(find)
        }
    }

    /// Whether a place in the book (a page and how far down it) is on the screen: turning pages, when its screen is the
    /// one shown (either page of a spread, the half of a wide page read split); in the column, when it lies between the
    /// top of the screen and its foot. A place off the book's pages (a mark kept by a longer copy of the file) is on no
    /// screen: the faces would take it to the first or the last.
    func shows(page target: Int, within height: Double) -> Bool {
        guard ready, (0..<count).contains(target) else { return false }
        guard vertical else { return faces.screen(page: target, within: height) == slot }
        if target == page, abs(height - within) < 0.0005 { return true }
        guard let end = columnEnd, (target, height) >= (page, within) else { return false }
        return (target, height) < (end.page, end.within)
    }

    /// The reader leaves these pages (another book, or this one shown Adapted): the translation starts nothing more.
    func stopWork() {
        #if os(iOS) || os(macOS)
        madeTranslation?.stopWork()
        #endif
    }

    /// Brings a mark of a page into sight once that page's text is read.
    private func reveal(_ mark: Highlight) {
        let page = mark.chapter
        Task {
            await loadText([page])
            guard let text = texts[page] else { return }
            let start = mark.position.offset ?? 0
            let rects = text.rects(for: start..<(start + max(mark.length, 1)))
            guard let first = rects.first else { return }
            focus = (page, rects.dropFirst().reduce(first) { $0.union($1) })
            focusToken += 1
        }
    }

    /// Takes the focus once it is shown, so a later turn does not bring it back.
    func takeFocus() -> (page: Int, rect: CGRect)? {
        defer { focus = nil }
        return focus
    }

    /// Tells the book where the reader is now: the page becomes the current chapter, its text is read for a
    /// bookmark's words, and the place is saved.
    private func commit(byReader: Bool = true) {
        guard ready else { return }
        let target = page
        // Turning pages the place keeps the half of a wide page read split; old builds read it as the page's top.
        reader.withinPage = within
        let atEnd = !vertical && !canTurn(1)
        commitTask?.cancel()
        commitTask = Task {
            let blocks = await reader.blocks(of: target)
            guard !Task.isCancelled, target == page else { return }
            // A turn by the reader is reading first, so `enter` saves the page it reached (the first turn too).
            if byReader { reader.readerMoved() }
            // The blocks go along: the reader's cache may have let them go meanwhile.
            reader.enter(target, blocks: blocks, topBlock: 0)
            if vertical {
                noteColumnEnd(of: target)
                reader.noteBookEnd(columnAtEnd)
            } else {
                // The whole page is on the screen, its end with it, except the first half of a wide page read split:
                // the end of its page (and of the book, on the last page) is on the next screen, so the place saved here
                // stays on this half.
                let all = faces
                if all.showsEnd(ofScreen: all.screen(page: target, within: within)) {
                    reader.noteScreenEnd(block: .max, offset: .max)
                } else {
                    reader.noteScreenEnd(block: 0, offset: max(blocks.first?.plainText.utf16.count ?? 0, 1))
                }
                reader.noteBookEnd(atEnd)
            }
        }
        drawAhead()
    }

    /// In the column, where the screen ends in the page at its top: inside it, or past its end.
    private func noteColumnEnd(of page: Int) {
        guard let end = columnEnd, end.page == page, end.within < 0.999, let blocks = reader.cachedBlocks(of: page) else {
            reader.noteScreenEnd(block: .max, offset: .max)
            return
        }
        let length = blocks.first?.plainText.utf16.count ?? 0
        reader.noteScreenEnd(block: 0, offset: Int(Double(length) * end.within))
    }

    // MARK: Pictures

    /// The printed part of a page as a share of it: the whole page until it is measured, or when margins stay.
    func crop(of page: Int) -> CGRect {
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard cropping, let found = crops[page] else { return whole }
        // A thin border stays around the print, so letters never touch the edge of the screen.
        return found.insetBy(dx: -0.015, dy: -0.012).intersection(whole)
    }

    /// Whether the margins of a page are known, so it can be drawn cut.
    func cropReady(_ page: Int) -> Bool { !cropping || crops[page] != nil }

    /// Measures the margins of pages on a small picture of each, once per page.
    func measureCrops(_ wanted: [Int]) async {
        guard cropping else { return }
        let todo = wanted.filter { crops[$0] == nil && !measuring.contains($0) && $0 >= 0 && $0 < count }
        guard !todo.isEmpty else { return }
        measuring.formUnion(todo)
        defer { measuring.subtract(todo) }
        for page in todo {
            let request = PageRenderRequest(page: page, pixelSize: PageRenderRequest.fitted(sizes[safe: page] ?? .zero,
                                                                                            in: CGSize(width: 240, height: 240)))
            guard let probe = try? await renderer.image(request, lane: .small) else { continue }
            let found = await Task.detached(priority: .userInitiated) { PageCrop.contentBounds(of: probe) }.value
            crops[page] = found
            cropsVersion += 1
        }
    }

    /// The room of one column of pages that turn: the screen cut into its columns.
    var cellSize: CGSize { CGSize(width: viewport.width / CGFloat(max(columns, 1)), height: viewport.height) }

    /// How a face stands in its column, as the book is drawn left to right (`column` 0 on the left; a book read from
    /// right to left is drawn so and mirrored as a whole): the part of the page shown and its size, fitted whole
    /// below the sensor housing; in two columns against the fold, so the halves of a wide page meet as printed.
    func faceGeometry(_ face: PagePiece, column: Int) -> (item: ScreenGeometry.Item, frame: CGRect) {
        let region = PageLayout.rect(face.share(of: crop(of: face.page)), of: sizes[safe: face.page] ?? .zero)
        let cell = cellSize
        let room = CGSize(width: cell.width, height: max(cell.height - topInset, 1))
        let fitted = PageLayout.fitted(region.size, in: room, fit: .page)
        let x = columns == 2 ? (column == 0 ? cell.width - fitted.width : 0) : (cell.width - fitted.width) / 2
        let y = topInset + (room.height - fitted.height) / 2
        return (ScreenGeometry.Item(page: face.page, region: region, size: fitted), CGRect(origin: CGPoint(x: x, y: y), size: fitted))
    }

    // MARK: Points

    /// The page under a point of the screen turned page by page, and the point in that page's own points: through
    /// the mirror of a book read from right to left, the zoom and move the pages are shown with, and the columns.
    func screenPoint(_ point: CGPoint) -> (Int, CGPoint)? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        var at = point
        if rightToLeft { at.x = viewport.width - at.x }
        let zoom = max(shownZoom, 0.01)
        let centre = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        at = CGPoint(x: centre.x + (at.x - centre.x - shownPan.width) / zoom, y: centre.y + (at.y - centre.y - shownPan.height) / zoom)
        let cell = cellSize
        let column = min(max(Int(at.x / max(cell.width, 1)), 0), columns - 1)
        guard let face = faces.face(at: slot + column) else { return nil }
        let (item, frame) = faceGeometry(face, column: column)
        let local = CGPoint(x: at.x - CGFloat(column) * cell.width, y: at.y)
        guard frame.width > 0, frame.height > 0, frame.contains(local) else { return nil }
        return (item.page, CGPoint(x: item.region.minX + (local.x - frame.minX) / frame.width * item.region.width,
                                   y: item.region.minY + (local.y - frame.minY) / frame.height * item.region.height))
    }

    /// The page under a point of the vertical column, and the point in that page's own points.
    func columnPoint(_ point: CGPoint) -> (Int, CGPoint)? {
        let cached = cachedStrip(zoom: columnZoom)
        let strip = cached.strip
        guard let hit = strip.locate(columnTop + point.y - topInset) else { return nil }
        let page = hit.page
        let width = columnWidth(for: page) * columnZoom, height = strip.height(of: page)
        // The rows are centred in a column as wide as the screen or as the widest row.
        let widest = max(viewport.width, cached.widestBase * columnZoom)
        let x = columnLeft + point.x - (widest - width) / 2
        guard width > 0, height > 0, x >= 0, x <= width else { return nil }
        let region = PageLayout.rect(crop(of: page), of: sizes[safe: page] ?? .zero)
        return (page, CGPoint(x: region.minX + x / width * region.width, y: region.minY + hit.y / height * region.height))
    }

    /// How far down a page a rect of it (page points) is, 0...1, in the column.
    func share(of rect: CGRect, on page: Int) -> Double {
        let region = PageLayout.rect(crop(of: page), of: sizes[safe: page] ?? .zero)
        guard region.height > 0 else { return 0 }
        return Double(min(max((rect.minY - region.minY) / region.height, 0), 1))
    }

    private struct StripKey: Equatable {
        var count: Int
        var ready: Bool
        var viewport: CGSize
        var sideMargin: CGFloat
        var cropping: Bool
        var cropsVersion: Int
        var sizesVersion: Int
        var zoom: CGFloat
    }

    @ObservationIgnored private var cropsVersion = 0
    @ObservationIgnored private var stripCache: (key: StripKey, strip: PageStrip, widestBase: CGFloat)?

    /// The width of the column in the vertical mode, before any zoom: as wide as the reader's margins leave the
    /// screen, as the text scrolls, whatever the page's height.
    func columnWidth(for page: Int) -> CGFloat {
        guard viewport.width > 0, viewport.height > 0 else { return max(viewport.width, 0) }
        return max(viewport.width - 2 * min(max(sideMargin, 0), viewport.width / 4), 1)
    }

    /// The pages one under another, at their width in the column.
    func strip(zoom: CGFloat) -> PageStrip {
        cachedStrip(zoom: zoom).strip
    }

    private func cachedStrip(zoom: CGFloat) -> (strip: PageStrip, widestBase: CGFloat) {
        _ = crops.count
        let key = StripKey(count: count, ready: ready, viewport: viewport, sideMargin: sideMargin, cropping: cropping,
                           cropsVersion: cropsVersion, sizesVersion: sizesVersion, zoom: zoom)
        if let cached = stripCache, cached.key == key {
            return (cached.strip, cached.widestBase)
        }
        var widestBase: CGFloat = 0
        var heights: [CGFloat] = []
        heights.reserveCapacity(count)
        for page in 0..<count {
            let baseWidth = columnWidth(for: page)
            if baseWidth > widestBase { widestBase = baseWidth }
            let size = PageLayout.rect(crop(of: page), of: sizes[safe: page] ?? .zero).size
            guard size.width > 0 else {
                heights.append(0)
                continue
            }
            heights.append(baseWidth * zoom * size.height / size.width)
        }
        let built = PageStrip(heights: heights, gap: isComic ? 0 : 8)
        stripCache = (key, built, widestBase)
        return (built, widestBase)
    }

    /// The picture to ask for a page shown at `size` points on a screen of `scale` pixels per point.
    func request(page: Int, region: CGRect, size: CGSize, scale: CGFloat) -> PageRenderRequest {
        let whole = CGRect(origin: .zero, size: sizes[safe: page] ?? .zero)
        let part = region.width > 0 && abs(region.width - whole.width) + abs(region.height - whole.height) > 0.5 ? region : nil
        return PageRenderRequest(page: page, pixelSize: PageLayout.pixels(for: size, scale: scale), region: part)
    }

    /// The display scale of the screen the reader is on, set by the view.
    @ObservationIgnored var displayScale: CGFloat = 2

    /// Draws the screens next to the one shown, so a turn finds them ready.
    private func drawAhead() {
        ahead?.cancel()
        guard ready, viewport.width > 0, !vertical else { return }
        let all = faces, step = all.step
        let around = PageLayout.prefetch(around: slot / step, count: all.screens).map { $0 * step }
        let scale = displayScale
        // Only the pages of the screen shown and of those drawn ahead keep their pictures; the rest are let go now
        // rather than when the byte limit is reached.
        renderer.keepOnly(pages: Set(([slot] + around).flatMap { all.pages(from: $0) }))
        ahead = Task {
            await measureCrops(around.flatMap { all.pages(from: $0) })
            guard !Task.isCancelled else { return }
            let requests = around.flatMap { start in
                (0..<step).compactMap { column -> PageRenderRequest? in
                    guard let face = all.face(at: start + column) else { return nil }
                    let item = faceGeometry(face, column: column).item
                    return request(page: item.page, region: item.region, size: item.size, scale: scale)
                }
            }
            // Drawn in this task, so the next turn's cancel stops what is left, and behind the pictures on screen.
            await renderer.drawAhead(requests)
            if !Task.isCancelled { aheadToken += 1 }
        }
    }

    /// Lets go of every picture, after a memory warning or when the app leaves the screen, and of what the book
    /// keeps to draw faster (decoded layers and pictures, open documents).
    func purge(all: Bool) {
        ahead?.cancel()
        renderer.purge(keeping: all ? 0 : 0.3)
        let pages = pages
        Task.detached(priority: .utility) { pages.releaseCaches() }
        #if os(iOS) || os(macOS)
        madeTranslation?.purge()
        #endif
        if all {
            texts = [:]
            textOrder = []
        }
    }

    // MARK: Text

    /// Reads the text of pages that have none loaded yet; a few dozen pages are kept.
    func loadText(_ wanted: [Int]) async {
        guard hasText else { return }
        for page in wanted where texts[page] == nil && !loadingText.contains(page) && page >= 0 && page < count {
            loadingText.insert(page)
            let pages = pages
            let found = await Task.detached(priority: .userInitiated) { try? pages.text(ofPage: page) }.value
            loadingText.remove(page)
            guard let found else { textless.insert(page); continue }
            texts[page] = found
            textOrder.append(page)
            if textOrder.count > 24 { texts[textOrder.removeFirst()] = nil }
        }
    }

    // MARK: Lift after a jump

    /// Pages whose text could not be read: a lift waits for no text there.
    private(set) var textless: Set<Int> = []

    /// A jump to a page from the panel or the scroll bar: the top band of the page lifts once it is on screen.
    func liftPage(_ page: Int) {
        reader.liftParagraph(at: ReadingPosition(chapter: page, block: 0, fractionInChapter: 0))
    }

    /// Whether the page can draw a lift now: one that names a character waits for the page's text, which says
    /// where its lines are (a page without text lifts its top band).
    func liftReady(_ lift: ParagraphLift) -> Bool {
        lift.offset == nil || !hasText || texts[lift.chapter] != nil || textless.contains(lift.chapter)
    }

    /// The lines of the character a lift names, in page points; nil for the top band.
    func liftTarget(_ lift: ParagraphLift) -> CGRect? {
        // The end of a page (`Int.max`) names no character of it.
        guard let offset = lift.offset, offset >= 0, offset < Int.max, let text = texts[lift.chapter] else { return nil }
        let rects = text.rects(for: offset..<(offset + 1))
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    /// Where a rect of a page (page points) stands on its tile in the column, drawn at `shown`.
    func tileRect(of rect: CGRect, on page: Int, shown: CGSize) -> CGRect? {
        let region = PageLayout.rect(crop(of: page), of: sizes[safe: page] ?? .zero)
        guard region.width > 0, region.height > 0 else { return nil }
        let sx = shown.width / region.width, sy = shown.height / region.height
        return CGRect(x: (rect.minX - region.minX) * sx, y: (rect.minY - region.minY) * sy, width: rect.width * sx, height: rect.height * sy)
    }

    /// The part of the screen in sight over a page of the column, in the coordinates of its tile: from the top of
    /// the screen below the sensor housing to its foot, and across the screen's width.
    func columnSight(of page: Int) -> CGRect? {
        let cached = cachedStrip(zoom: columnZoom)
        let strip = cached.strip
        guard page >= 0, page < strip.count else { return nil }
        let width = columnWidth(for: page) * columnZoom
        // The rows are centred in a column as wide as the screen or as the widest row (`columnPoint`).
        let widest = max(viewport.width, cached.widestBase * columnZoom)
        return CGRect(x: columnLeft - (widest - width) / 2, y: columnTop - strip.offset(page: page, within: 0),
                      width: viewport.width, height: max(viewport.height - topInset, 0))
    }

    /// The marks to draw on a page, in page points: highlights, finds and the sentence being read.
    func marks(on page: Int, paint: PageMarks) -> [PageMark] {
        guard let text = texts[page] else { return [] }
        func rects(_ mark: Highlight) -> [CGRect] {
            let start = mark.position.offset ?? 0
            return text.rects(for: start..<(start + max(mark.length, 1)))
        }
        var found: [PageMark] = []
        for mark in paint.highlights where mark.chapter == page {
            found += rects(mark).map { PageMark(rect: $0, kind: .highlight(mark.colour, selected: mark.id == paint.selected), id: mark.id) }
        }
        for mark in paint.finds where mark.chapter == page {
            found += rects(mark).map { PageMark(rect: $0, kind: .find(current: mark.id == paint.currentFind), id: mark.id) }
        }
        if let spoken = paint.spoken, spoken.chapter == page {
            found += rects(spoken).map { PageMark(rect: $0, kind: .spoken, id: spoken.id) }
        }
        return found
    }

    /// The highlight under a point of a page, in page points.
    func highlight(at point: CGPoint, on page: Int) -> Highlight? {
        guard let text = texts[page] else { return nil }
        return reader.highlights.filter { $0.chapter == page }.first { mark in
            let start = mark.position.offset ?? 0
            return text.rects(for: start..<(start + max(mark.length, 1))).contains { $0.insetBy(dx: -2, dy: -2).contains(point) }
        }
    }

    /// Where the word under a point of a page (or within a finger's width of it) starts in the page's text; nil
    /// off the text or before the page's text is read.
    func wordOffset(at point: CGPoint, on page: Int) -> Int? {
        guard let text = texts[page], let word = text.words.min(by: { distance($0.rect, point) < distance($1.rect, point) }),
              distance(word.rect, point) < 24 else { return nil }
        return word.range.lowerBound
    }

    /// Highlights the sentence under a point of a page and picks it out.
    func highlightSentence(at point: CGPoint, on page: Int, colour: Int) {
        guard let text = texts[page], let word = text.words.min(by: { distance($0.rect, point) < distance($1.rect, point) }),
              distance(word.rect, point) < 24 else { return }
        if let known = highlight(at: point, on: page) {
            reader.select(known.id)
            return
        }
        let string = text.string as NSString
        var sentence = NSRange(location: word.range.lowerBound, length: word.range.count)
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.bySentences, .substringNotRequired]) { _, range, _, stop in
            if NSLocationInRange(word.range.lowerBound, range) {
                sentence = range
                stop.pointee = true
            }
        }
        // A sentence ends where its words do, not with the spaces after it.
        let words = string.substring(with: sentence)
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lead = (words as NSString).range(of: trimmed).location
        let offset = lead == NSNotFound ? 0 : max(lead, 0)
        let start = sentence.location + offset
        let length = (trimmed as NSString).length
        let flat = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let position = ReadingPosition(chapter: page, block: 0, fractionInChapter: 0, chapterTitle: reader.chapters[safe: page]?.title ?? "",
                                       snippet: String(text.string.prefix(48)), offset: start)
        let mark = Highlight(position: position, length: length, text: flat, colour: colour)
        store.setHighlights([mark] + reader.highlights, for: reader.bookID)
        reader.select(mark.id)
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX), dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

/// A screen of pages laid out: each page with the part of it shown and its size in points before zoom.
struct ScreenGeometry: Equatable {
    struct Item: Equatable {
        var page: Int
        /// The part of the page shown, in page points from its top left.
        var region: CGRect
        var size: CGSize
    }

    var items: [Item]
    var size: CGSize
}

/// What may be marked on pages, gathered once per drawing.
struct PageMarks: Equatable {
    var highlights: [Highlight] = []
    var selected: UUID?
    var finds: [Highlight] = []
    var currentFind: UUID?
    var spoken: Highlight?
}

/// One mark on a page.
struct PageMark: Identifiable, Equatable {
    enum Kind: Equatable {
        case highlight(Int, selected: Bool)
        case find(current: Bool)
        case spoken
    }

    var rect: CGRect
    var kind: Kind
    var id: UUID
    // Several rectangles belong to one mark, so the identity takes its place too.
    var key: String { "\(id)-\(Int(rect.minX))-\(Int(rect.minY))" }
}

extension ReaderTheme {
    /// The theme's paper and ink for pages drawn in them, in the light or the dark appearance.
    func pageTone(dark: Bool) -> PageTone {
        PageTone(paper: .init(hex: paperHex(dark: dark)), ink: .init(hex: inkHex(dark: dark)))
    }
}

// MARK: The book's scroll bar

/// The column of pages gives the scroll bar a book of text has (`BookScrollBar`): the share of the book above the
/// top of the screen, counted in pages, and the section of the book's outline at a share of it.
extension PageReaderModel: BookScrollPlace {
    var progress: Double {
        guard count > 0 else { return 0 }
        return min(max((Double(page) + within) / Double(count), 0), 1)
    }

    func go(toFraction fraction: Double) async {
        guard count > 0 else { return }
        let spot = min(max(fraction, 0), 1) * Double(count)
        let target = min(Int(spot), count - 1)
        reader.readerJumped()
        jump(to: target, within: min(max(spot - Double(target), 0), 0.999))
        await settle()
        await reader.listenHere()
    }

    func chapterTitle(atFraction fraction: Double) -> String {
        guard count > 0 else { return "" }
        let target = min(Int(min(max(fraction, 0), 1) * Double(count)), count - 1)
        let page = String(localized: "Page \(name(of: target))")
        guard let section = outline.last(where: { $0.page <= target })?.title, !section.isEmpty else { return page }
        return "\(section) · \(page)"
    }
}
