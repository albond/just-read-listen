import Formats
import Library
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// One open book: its content, the chapter on screen and the place in it.
@Observable
final class ReaderModel {
    let bookID: Book.ID
    private let store: LibraryStore

    private(set) var content: CombinedContent?
    /// The book is of pages with a text layer: it can be shown Original (its pages) or Adapted (its text set by the
    /// reader).
    private(set) var adaptable = false
    /// The book is shown Adapted: its pages' text, set like any book of text.
    var adapted: Bool { content?.isAdapted ?? false }
    /// While Adapted, the places the reader shows and the Original places the library keeps for them. The blocks shown
    /// have the book's rules for the page applied, so the places are mapped through them too.
    private var places: PageReflowPlaces? { content.flatMap { PageReflowPlaces($0, rules: pageRules) } }
    private(set) var chapter = 0
    private(set) var blocks: [Block] = []
    /// The note a tap on its mark opened, shown over the page.
    var shownNote: ShownNote?
    /// An address outside the book a tap on a link asks to open; it opens only once the reader says so.
    var pendingLink: URL?
    private(set) var failure: String?
    /// Changes on every chapter load, so the page can be rebuilt from the top.
    private(set) var loadToken = 0
    /// Changes whenever the book's content is opened or its chapter structure changes, so panels reload their catalogs.
    private(set) var contentToken = 0
    /// Where to scroll after a chapter loads.
    private(set) var landing = 0
    /// The reader's place: the block and the UTF-16 offset into its text (`Block.plainText`) of the first
    /// fully visible character on the screen.
    private var topBlock = 0
    @ObservationIgnored private(set) var currentOffset = 0
    /// The chapter was opened at its end (going back from the next one) and the reader has not moved since: pages
    /// show its last page rather than a page that opens with its last block.
    @ObservationIgnored private(set) var openedAtEnd = false
    /// The pages of the chapter a page turn is crossing into, cut ahead by the page view. The view made for that
    /// chapter starts with them, so the turn does not land on an empty frame while the chapter is cut again.
    @ObservationIgnored var crossingPages: (chapter: Int, pages: ChapterPages, spread: Bool, atEnd: Bool)?
    /// The pages the shelf cut for the picture of the open page: the page view takes them as its first layout when
    /// it would cut exactly these, so the book opens on one cut.
    @ObservationIgnored var openingCut = OpeningHandover<OpeningCutKey, ChapterPages>()
    /// Changes when a jump within the chapter on screen moved the place: the view on screen shows it without
    /// being laid out again.
    private(set) var placeToken = 0
    /// One opening at a time: the shelf and the reader both ask for it; the second joins the first.
    @ObservationIgnored private let opening = SingleFlight<Int, Void>()
    /// The running lines found in the book of pages that is open, for the voice; made anew for new files.
    @ObservationIgnored private var runningLines: (identity: CombinedPages.Identity, finder: RunningLines)?
    /// Opened once the reader has drawn its first screen of this book (text, cover, pages or a message): the
    /// shelf's picture of the open page dissolves into it only then, or after `FirstFrameGate.standardCap`.
    @ObservationIgnored let firstFrame = FirstFrameGate()

    /// The reader's first screen is set: it is drawn in the next frame, and the gate opens with that frame.
    func noteFirstFrame() {
        guard !firstFrame.isOpen else { return }
        Task { @MainActor in
            await Task.yield()
            firstFrame.open()
        }
    }
    /// The fonts of this book, for every layout of its text.
    private(set) var fonts = FontBook()
    @ObservationIgnored private var lastSave = Date.distantPast
    /// The book's files as the content on screen was opened from them: which chapters show, their titles and
    /// how each file was read. When the library changes them, the content is opened again.
    @ObservationIgnored private var openedFiles: [BookFile] = []
    /// Chapters already read from the file, so the reader can move into the next or previous one at once. The
    /// chapter being read and its neighbours always stay; others are kept while they fit in a byte budget and go
    /// first when memory runs short.
    @ObservationIgnored private var cache = ChapterWindow<[Block]>()
    /// Chapters laid out for the screen and let go from the column, for coming back to them without laying them out
    /// again. Cost-limited, emptied on a memory warning, and of use only while the width and the look of the text stay.
    @ObservationIgnored private(set) var layouts = ReaderModel.makeLayouts()
    /// Chapters set at a width in a look of the text, with their line tables: the pages are cut from them again when
    /// only the page height changes, and the scrolling column at the same width takes them as they are. The chapters
    /// around the place are pinned by the page view; the rest are cost-limited and emptied on a memory warning.
    @ObservationIgnored private(set) var columns = ReaderModel.makeColumns()
    /// Chapters' segments in the look of the text and their line tables by width: a theme change,
    /// a width seen before or a chapter whose table is stored makes a column that shapes only the lines it shows.
    @ObservationIgnored private(set) var shelf = ReaderModel.makeShelf()
    /// The chapters' text changed (other replacement rules, other files) and the chapters are being read again: the
    /// layouts above are made anew once the new text is in place (`show`). Until then they stay as they are, so work
    /// under way on the old text writes only into them and never into the ones the new text is laid out with.
    @ObservationIgnored private var textChanged = false
    /// Counts the times the layouts were made anew for a new text: a view that laid out the old one keeps nothing of
    /// it once this has moved on.
    @ObservationIgnored private(set) var textEpoch = 0
    /// Every chapter's line table at the width and look the reader settled on, once the page index has them all: the
    /// pages are numbered for the whole book from them. Nil until then, and again after anything that changes the
    /// chapters' text.
    private(set) var bookTables: BookTables?
    #if DEBUG
    /// For a test run: the place last saved, "chapter:block:offset" ("end" past the chapter's text).
    private(set) var savedForTests = ""
    /// For a test run: the text width the page index last stored and pinned the chapter on screen at (a final commit).
    var indexedWidthForTests = ""
    /// For a test run: lines shaped from a stored table that failed their check this launch.
    var indexCheckFailuresForTests = 0
    /// For a test run: how many chapters were laid out from a stored line table.
    var fromIndexForTests = 0
    #endif
    /// The page number the pages on screen show, for the status line under one column; nil while the text scrolls.
    var pageLabel: PageLabel?
    /// The replacement rules the chapters in the cache were read with: rules that arrive by sync are told apart
    /// from them and applied at once.
    @ObservationIgnored private var rulesRead: [TextReplacement]?
    /// Changes when a neighbouring chapter arrives in the cache.
    private(set) var cacheToken = 0
    /// Where the screen ends: the block and offset of the first line below it, nil when the chapter ends on it.
    @ObservationIgnored private var screenEnd: (block: Int, offset: Int)?
    /// Where the screen starts when that is before the place being kept: a page shows the start of the page
    /// that holds the place. Bookmarks go by what is on screen; the place itself stays exact.
    @ObservationIgnored private var screenStart: (block: Int, offset: Int)?
    /// The bookmark on the screen right now, if there is one.
    private(set) var markHere: Bookmark?
    /// The highlight picked out to be coloured, noted or removed.
    private(set) var selectedHighlight: UUID?
    /// The search through this book.
    let search = SearchModel()

    /// The book read in translation, nil while it is read as written: then nothing of it is made and reading
    /// costs nothing more. Everything the reader keeps (the place, bookmarks, highlights) stays in the original's
    /// terms; the screen, the voice and search work on the text shown.
    private(set) var translated: TranslatedContent?
    /// Changes when translations that came in were taken into the text: the column is laid out again, in place.
    private(set) var textToken = 0
    /// The reader's hand moves the column: translations that came in wait until it lets go.
    @ObservationIgnored var handHoldsText = false
    @ObservationIgnored private var translationWork = TranslationWork()
    /// Reading the book aloud.
    let narrator = Narrator()
    /// The lock on the voice's strip is closed: the page ignores every touch until the lock is held. It stays closed
    /// through a pause (headphones pausing a phone in a pocket) and opens when the reading stops.
    var listenLocked = false
    /// Counts touches on a locked page, so the lock can say how it opens.
    private(set) var lockNudges = 0

    func nudgeLock() { lockNudges += 1 }

    /// How much of the reader's own moving of the text is let through now: the page is locked, or the voice is
    /// reading (not paused) and the reader chose that it holds the text (`AppSettings.listenHoldsText`).
    func listenHold(_ settings: AppSettings) -> ListenHold {
        ListenHold(locked: listenLocked, holdsText: settings.listenHoldsText, speaking: narrator.speaking, paused: narrator.paused)
    }

    /// The text moves only with the voice: swipes, scrolls, wheels and turning taps do nothing; a tap on a sentence
    /// reads from there.
    func voiceHoldsText(_ settings: AppSettings) -> Bool { listenHold(settings).holdsText }
    /// Auto-scroll speed from 1 to 9, or 0 when the text does not move by itself.
    var autoSpeed = 0 {
        didSet {
            #if os(iOS) || os(visionOS)
            // The screen stays on while the text moves by itself.
            if (oldValue > 0) != (autoSpeed > 0) { UIApplication.shared.isIdleTimerDisabled = autoSpeed > 0 }
            #endif
            if autoSpeed > 0 { heardPlace = nil }
            clock?.autoScrolling = autoSpeed > 0
        }
    }
    /// Counts the time spent with the book for the statistics; set by the reading screen.
    @ObservationIgnored var clock: ReadingClock?

    /// How far auto-scroll moves the text each second at speed 1, in points; speed 9 is nine times as fast.
    static let autoPointsPerSecond: Double = 12
    /// Where the voice is, when the text should move there; changes count up so every move is seen.
    private(set) var followToken = 0
    @ObservationIgnored var readerVisible = true
    var drawsSpeech: Bool {
        #if os(iOS)
        readerVisible && UIApplication.shared.applicationState != .background
        #else
        readerVisible
        #endif
    }
    /// Where the voice is; `end` is the end of the sentence when the voice has just started it, nil for a word in it.
    @ObservationIgnored private(set) var followPlace: (chapter: Int, block: Int, offset: Int, end: Int?) = (0, 0, 0, nil)
    /// When the reader last moved through the book by hand; the text does not chase the voice right after.
    @ObservationIgnored private var movedByReader = Date.distantPast
    @ObservationIgnored private var manualReadStart: (Int, Int, Int, Double)?
    private var screenLocation: (Int, Int, Int, Double) { (chapter, topBlock, currentOffset, withinPage ?? 0) }

    /// Last actual speech callback, in the coordinates of the displayed text. Layout changes and a pause keep it.
    @ObservationIgnored private var heardPlace: ReadingPosition?

    /// The share reported to the player while it reads, independently of the last visible page.
    var playbackProgress: Double { heardPlace?.bookFraction ?? progress }

    func heard(_ sentence: SpokenSentence, at offset: Int) {
        guard narrator.speaking, !narrator.paused, chapters.indices.contains(sentence.chapter) else { return }
        var place = sentence.readingPosition(atOriginalOffset: offset)
        place.chapterTitle = chapters[place.chapter].title
        place.bookFraction = share(before: place.chapter, within: place.fractionInChapter)
        let first = heardPlace == nil
        if first { manualReadStart = nil }
        heardPlace = place
        save(first ? .checkpoint : .movement)
    }

    /// A remote pause or stop can be the last callback before the phone suspends.
    func voiceStopped(bySleep: Bool) {
        if heardPlace != nil { save(.stop) }
        stopRestTimer()
        playbackStopped?(bySleep)
    }

    /// The reader turned, scrolled or jumped somewhere themselves.
    func readerMoved(navigating: Bool = false) {
        movedByReader = .now
        if jumped || navigating {
            manualReadStart = nil
        } else if manualReadStart == nil, !narrator.speaking || narrator.paused {
            manualReadStart = screenLocation
        }
        if !narrator.speaking || narrator.paused || jumped { heardPlace = nil }
        reading = true
        clock?.ping()
    }

    /// Whether the book is really being read since it was opened or the app came back: a page turned, a scroll,
    /// a jump, the voice reading, the text moving by itself. Until then the place on screen is not saved, so
    /// opening a book or returning to the app never moves the place another device left.
    @ObservationIgnored private(set) var reading = false
    /// The place reached by a jump (contents, search, bookmark, scroll bar) and not saved yet.
    @ObservationIgnored private var jumped = false {
        didSet { if jumped { jumpToShow = true } }
    }
    /// A jump not told to `placeShown` yet: the reading rule starts a new session at its target.
    @ObservationIgnored private var jumpToShow = false
    /// When `placeShown` was last told.
    @ObservationIgnored private var lastShown = Date.distantPast
    /// The place last told to `placeShown`: while it stays on the screen (a scroll within one screen height), it is
    /// told again instead of the new top, so the reading rule sees one stay on one page.
    @ObservationIgnored private var toldPlace: ReadingPosition?
    /// Told of each place on screen while the book is being read, before saves are spaced out: the reading rule
    /// of "Continue from another device" counts the time on each page and the pages read.
    @ObservationIgnored var placeShown: ((ReadingPosition, ShownHow) -> Void)?
    /// The app came back to the front with the book open: the reading session may carry on.
    @ObservationIgnored var readingResumed: (() -> Void)?
    /// The reader started the voice or touched a sentence while it read (the sleep-timer margin counts from it).
    @ObservationIgnored var voiceTouched: (() -> Void)?
    @ObservationIgnored var playbackBegan: (() -> Void)?
    /// Whether it was the sleep timer that stopped playback.
    @ObservationIgnored var playbackStopped: ((Bool) -> Void)?
    /// Start the voice once the book is open ("Listen here": another device's voice goes on here).
    @ObservationIgnored var listenOnOpen = false

    /// How a place came on screen, for the reading rule.
    struct ShownHow: Equatable {
        /// The voice was reading it.
        var voice = false
        /// A page of a book of pages (PDF, comics).
        var image = false
        /// The target of a jump.
        var jump = false
    }
    /// Told of each place saved; true when it was reached by a jump.
    @ObservationIgnored var placeSaved: ((_ jump: Bool, _ confirmedManualRead: Bool) -> Void)?
    /// Where to open instead of the saved place: another device's place, taken from the offer to continue there.
    @ObservationIgnored var startPlace: ReadingPosition?
    /// `startPlace` is a jump the reader asked for (a find of the shelf's search through the books), not another
    /// device's place: the saved place is kept to go back to, and the place is saved as a jump.
    @ObservationIgnored var startIsJump = false
    /// The words of the shelf's search that found `startPlace`: the book opens stepping through its finds of them,
    /// with "Return to where I was" leading to the saved place, as a search inside the book does.
    @ObservationIgnored var startQuery: String?
    /// The place the book was opened at instead of its saved one (`startPlace`, which opening uses up), kept for what
    /// follows the opening: the reader shows that place rather than the cover, and "Listen here" reads from it.
    @ObservationIgnored private(set) var openedAt: ReadingPosition?
    /// The book opens, or was opened, at `startPlace` rather than at its saved place.
    var opensAtStartPlace: Bool { startPlace != nil || openedAt != nil }
    /// Told when the page has rested `restInterval` seconds after a saved place: the place goes to the other
    /// devices while the book stays open.
    @ObservationIgnored var placeRested: (() -> Void)?
    /// How long the page rests before `placeRested` (the "sync.placePause" setting).
    @ObservationIgnored var restInterval: TimeInterval = ReadingStops.idleStop
    /// The one-shot timer armed by each saved place.
    @ObservationIgnored private var restTimer: Task<Void, Never>?

    /// How long ago the reader last moved through the book by hand.
    var idleFor: TimeInterval { Date.now.timeIntervalSince(movedByReader) }

    /// The app came back to the front, or the reader moved to another device's place: what follows is reading
    /// only once the reader does something.
    func restartReading() {
        if let heardPlace {
            // SwiftUI may not have drawn a frame since locking. Show the last word even after a remote pause or stop.
            followPlace = (heardPlace.chapter, heardPlace.block, heardPlace.offset ?? 0, nil)
            if shows(storedHere) {
                followToken += 1
            } else {
                // A newly mounted page may never see a change of followToken. Set its opening anchor too.
                Task { [weak self] in
                    guard let self, self.heardPlace != nil, drawsSpeech else { return }
                    let latest = storedHere
                    await show(latest.chapter, at: .saved(latest), jump: true)
                }
            }
            return
        }
        reading = false
        manualReadStart = nil
        readingResumed?()
    }

    /// The place on screen now.
    var here: ReadingPosition {
        var place = ReadingPosition(chapter: chapter, block: topBlock, fractionInChapter: fractionRead, chapterTitle: chapterTitle,
                                    snippet: snippet, offset: currentOffset, char: anchor.char)
        place.bookFraction = progress
        return stored(place)
    }

    /// The reader's place as an exact character of the chapter.
    var anchor: TextAnchor {
        ChapterText.anchor(chapter: chapter, block: topBlock, offset: currentOffset, in: blocks, starts: blockStarts)
    }

    /// The place stands past the chapter's last character: the closing page of the book was on screen when it was
    /// saved. Pages then show the end of the chapter, never a page that opens with its last line.
    var placeIsPastText: Bool { anchor.isPastText(total: blockStarts.last ?? 0) }

    /// Whether the end of the screen is known yet, so `shows` can tell what is on it.
    var screenKnown: Bool { screenEnd != nil }

    /// Whether a place is on the screen: its character lies between the first line and the end of the screen,
    /// or, before the screen's end is known, in the block at the top.
    func shows(_ place: ReadingPosition) -> Bool {
        guard let content else { return false }
        let target = place.resolvedChapter(in: content.chapters)
        // In a book of fixed pages every place is block 0 of its page: the page reader tells whether the page and how far
        // down it are on its screen (two pages of a spread, a half of a wide page, the column's height in sight).
        if content.pageBook != nil {
            if let pageScreen, pageScreen.ready { return pageScreen.shows(page: target, within: place.withinPage) }
            return target == chapter && abs(place.withinPage - (withinPage ?? 0)) < 0.0005
        }
        guard target == chapter else { return false }
        let place = places?.shown(place) ?? place
        // A place in translation is one the reader made: its block holds, only its offset is mapped (cheap enough for
        // every place told while scrolling).
        let found: (block: Int, offset: Int)
        if let translated {
            let shown = translated.shownPlace(place)
            found = (shown.block, shown.offset ?? 0)
        } else {
            found = place.resolvedAnchor(in: blocks, chapter: chapter).place
        }
        let begin = start
        if let end = screenEnd, end > begin { return found >= begin && found < end }
        return found.block == topBlock
    }

    /// The reader jumped somewhere themselves (in a book of fixed pages: its pages, a typed page, the scroll bar):
    /// the place is saved as a jump, so the other devices take it even when it lies behind theirs.
    func readerJumped() {
        jumped = true
        readerMoved()
        recordJump()
    }

    /// A jump to another chapter from the contents.
    func jump(toChapter index: Int) async {
        jumped = true
        readerMoved()
        recordJump()
        await show(index, jump: true)
        liftParagraph(at: ReadingPosition(chapter: index, block: 0, fractionInChapter: 0))
    }

    // MARK: Steps and jump history

    /// A step asked for by a key or a menu item; the view on screen (pages, the column, a book of pages) carries
    /// it out by the shared rules of `ReaderMotion`. Each request has its own number, so the same step twice is seen twice.
    struct StepRequest: Equatable {
        var step: ReaderStep = .nextPage
        var number = 0
    }

    private(set) var stepRequest = StepRequest()

    func ask(_ step: ReaderStep) {
        readerMoved()
        stepRequest = StepRequest(step: step, number: stepRequest.number + 1)
    }

    /// The places jumped from, for ⌘[ and ⌘]. Kept while the book is open.
    private(set) var jumps = JumpHistory<ReadingPosition>()

    /// The reader is about to jump away from the place on screen.
    private func recordJump() {
        guard content != nil else { return }
        jumps.record(leaving: here)
    }

    /// Goes back to the place the last jump left.
    func goBack() async {
        guard let target = jumps.goBack(from: here) else { return }
        await revisit(target)
    }

    /// Goes forward again to the place left by going back.
    func goForward() async {
        guard let target = jumps.goForward(from: here) else { return }
        await revisit(target)
    }

    private func revisit(_ place: ReadingPosition) async {
        jumped = true
        readerMoved()
        await show(place.resolvedChapter(in: chapters), at: .saved(place), jump: true)
        liftParagraph(at: place)
    }

    /// After a jump through the contents or to a find, a voice that is reading goes on from the new place.
    func listenHere() async {
        guard narrator.speaking, let settings = narrator.settingsForRemote else { return }
        await narrator.start(chapter: chapter, block: start.block, offset: start.offset, settings: settings, whole: true)
    }

    /// A tap on a sentence while the voice reads: the voice goes on from that sentence, and the page follows it by
    /// itself. The reader's own moves are not counted, so the page follows at once.
    func listen(fromChapter chapter: Int, block: Int, offset: Int) {
        guard narrator.speaking, let settings = narrator.settingsForRemote else { return }
        select(nil)
        Task { await narrator.start(chapter: chapter, block: block, offset: offset, settings: settings) }
    }

    func listen(from spot: TextSpot) {
        listen(fromChapter: spot.chapter, block: spot.block, offset: spot.offset)
    }

    // MARK: What moves the text by itself

    /// What the reader is doing by itself, read from the voice, the lock and auto-scroll as they are now; a voice
    /// getting ready counts as the voice, so nothing else starts meanwhile.
    var activity: ReaderActivity {
        if let startingVoice { return .startingVoice(restore: startingVoice.restore) }
        if narrator.speaking { return .voice(paused: narrator.paused, locked: listenLocked) }
        return autoSpeed > 0 ? .autoScroll(speed: autoSpeed) : .idle
    }

    /// The voice asked to start and not reading yet: which request it is, and the auto-scroll speed it stopped.
    @ObservationIgnored private var startingVoice: (request: Int, restore: Int)?
    @ObservationIgnored private var voiceRequests = 0
    /// Counts the times the voice's player is to come up, however the voice was started (this screen, the watch,
    /// headphones, a widget, another device): the reading screen puts its controls, the cover and a picked highlight
    /// away for it, so the player is never hidden behind them.
    private(set) var playerCalls = 0
    /// Counts the times the voice was asked to read a book of pages that has no text: the reading screen says so.
    private(set) var noTextCalls = 0

    /// Every start of the voice comes here, from any source: another book's voice or auto-scroll, then what cannot
    /// run beside the voice here stop first, then `start` runs; `settings` are remembered for remotes.
    func startVoice(settings: AppSettings, _ start: @escaping (Narrator) async -> Narrator.StartOutcome) {
        // A book of pages without text (a comic, a scan, a PDF where its text cannot be read): Play says so rather
        // than staying silent, whoever pressed it (the screen, headphones, the watch).
        if let pages = content?.pageBook, !pages.hasText {
            noTextCalls += 1
            return
        }
        narrator.settingsForRemote = settings
        DeviceActivity.shared.starting(.startVoice, in: self)
        run(activity.next(.startVoice), start: start)
    }

    /// Auto-scroll at `speed`: another book's voice or auto-scroll, and a voice that reads here, stop first.
    func startAutoScroll(speed: Int) {
        DeviceActivity.shared.starting(.startAutoScroll(speed: speed), in: self)
        run(activity.next(.startAutoScroll(speed: speed)))
    }

    /// Another book's reader started its voice or auto-scroll: this one stops its own (`event` is the stop).
    func giveWay(_ event: ReaderActivity.Event) {
        run(activity.next(event))
    }

    func stopAutoScroll() {
        run(activity.next(.stopAutoScroll))
    }

    /// The voice stopped by itself or was stopped elsewhere. The narrator has already let go, so the voice it left
    /// is rebuilt from the lock, which opens with it.
    func voiceEnded() {
        guard startingVoice == nil else { return }
        run(ReaderActivity.voice(paused: narrator.paused, locked: listenLocked).next(.voiceEnded))
    }

    private func run(_ step: ReaderActivity.Step, start: ((Narrator) async -> Narrator.StartOutcome)? = nil) {
        if case .startingVoice(let restore) = step.state {
            // Only a new start is a new request; an event the waiting voice ignores leaves it waiting as it was.
            if step.effects.contains(.startVoice) {
                voiceRequests += 1
                startingVoice = (voiceRequests, restore)
            }
        } else {
            startingVoice = nil
        }
        for effect in step.effects {
            switch effect {
            case .stopAutoScroll: autoSpeed = 0
            case .startAutoScroll(let speed), .restoreAutoScroll(let speed): autoSpeed = speed
            case .stopVoice: narrator.stop()
            case .openLock: listenLocked = false
            case .pauseVoice: if !narrator.paused { narrator.togglePause() }
            case .resumeVoice: if narrator.paused { narrator.togglePause() }
            case .showPlayer: playerCalls += 1
            case .startVoice:
                guard let start else { break }
                let narrator = narrator
                guard let request = startingVoice?.request else {
                    // The voice already reads: it moves to the new place, and its player comes up meanwhile.
                    Task { await start(narrator) }
                    break
                }
                Task {
                    let outcome = await start(narrator)
                    // A newer start or a stop came meanwhile: that one decides.
                    guard startingVoice?.request == request else { return }
                    switch outcome {
                    case .started: run(activity.next(.voiceStarted))
                    case .nothingToRead: run(activity.next(.voiceFailedToStart))
                    // Stopped by a path that does not come here (the book closing): nothing is given back.
                    case .overtaken: startingVoice = nil
                    }
                }
            }
        }
    }

    /// Starts reading aloud where listening last stopped when that place is on the screen, else from the first
    /// sentence on screen; stops auto-scroll and remembers `settings` for remotes.
    func startListeningFromScreen(settings: AppSettings) {
        // A stopped voice can be started by a remote before the screen has caught up with the last word.
        if let heardPlace, !narrator.speaking {
            startVoice(settings: settings) { narrator in
                await narrator.start(chapter: heardPlace.chapter, block: heardPlace.block, offset: heardPlace.offset ?? 0,
                                     settings: settings)
            }
            return
        }
        let top = start
        // In a book of fixed pages every place is block 0 of its page, so only the screen's top is used there.
        let resumed = content?.pageBook != nil ? nil
            : ListenStart.resume(stopped: narrator.lastStopped, chapter: chapter, start: top,
                                 end: screenEnd.flatMap { $0 > top ? $0 : nil })
        let place = (chapter: chapter, block: resumed?.block ?? top.block, offset: resumed?.offset ?? top.offset)
        startVoice(settings: settings) { narrator in
            // From the top of the screen a sentence that began above it is passed over; a stopped place is the
            // start of the sentence that was being read, which is read again.
            await narrator.start(chapter: place.chapter, block: place.block, offset: place.offset, settings: settings,
                                 whole: resumed == nil)
        }
    }

    /// Reads a chapter aloud from its start (the watch's list of chapters).
    func startListening(chapter: Int, settings: AppSettings) {
        startVoice(settings: settings) { narrator in
            await narrator.start(chapter: chapter, block: 0, offset: 0, settings: settings)
        }
    }

    /// Starts again from the sentence being read, with the voice as it is set now.
    func restartVoice(settings: AppSettings) {
        startVoice(settings: settings) { narrator in
            await narrator.restart(settings: settings)
            return narrator.speaking ? .started : .nothingToRead
        }
    }

    /// Starts reading aloud at a place another device's voice was at ("Listen here"), from the sentence that holds
    /// it; stops auto-scroll and remembers `settings` for remotes. A place in another chapter than the one on screen,
    /// or a book of fixed pages, starts from the screen.
    func startListening(at position: ReadingPosition, settings: AppSettings) {
        guard let content, content.pageBook == nil, position.resolvedChapter(in: content.chapters) == chapter else {
            startListeningFromScreen(settings: settings)
            return
        }
        let place = shownAnchor(position, chapter: chapter, in: blocks).place
        let chapter = chapter
        startVoice(settings: settings) { narrator in
            await narrator.start(chapter: chapter, block: place.block, offset: place.offset, settings: settings)
        }
    }

    /// Builds the `MarkPaint` for the current highlights, search hits, and spoken sentence.
    func markPaint(settings: AppSettings, in environment: EnvironmentValues) -> MarkPaint {
        let search = search.paint
        return MarkPaint(marks: shownHighlights, selected: selectedHighlight, colours: HighlightColour.cgColors,
                         found: search.marks, current: search.current,
                         spoken: settings.spokenMark == .none ? nil : narrator.currentMark,
                         spokenColour: (settings.spokenMark == .underline ? settings.accent.tint : settings.accent.color)
                             .resolve(in: environment).cgColor,
                         spokenUnderline: settings.spokenMark == .underline,
                         spokenSaid: settings.spokenMark == .none ? nil : narrator.currentSaid)
    }

    init(bookID: Book.ID, store: LibraryStore) {
        self.bookID = bookID
        self.store = store
        narrator.model = self
        // Registered once the narrator knows its book, so the watch and the widgets see it from the first Listen.
        WatchBridge.shared.track(narrator)
        DeviceActivity.shared.track(self)
        #if os(iOS)
        ListeningPresence.shared.track(narrator)
        #endif
    }

    var book: Book? { store.book(bookID) }
    var coverURL: URL? { book.flatMap { store.shownCoverURL(for: $0, size: .large) } }

    /// Moves the text to where the voice is, unless that place is already on the screen.
    /// The page view and the column each know best whether the place is in sight, so they decide; the reader's
    /// own moves are left alone for a while.
    /// `end` is the end of the sentence the voice has just started; a word within it comes without one.
    func follow(chapter: Int, block: Int, offset: Int, end: Int? = nil) {
        translationFocus()
        guard drawsSpeech else { return }
        if Date.now.timeIntervalSince(movedByReader) < 8 { return }
        followPlace = (chapter, block, offset, end)
        followToken += 1
    }
    /// Height in the text column at the top edge of the window, kept by the scrolling view for the closing animation.
    @ObservationIgnored var viewTop: CGFloat?
    /// Centre of the text column in the window, kept for the same purpose.
    @ObservationIgnored var viewCenterX: CGFloat?
    /// The live scrolling column held weakly so closing `ReaderSnapshot` reuses the already-typeset `FlowLayout`.
    @ObservationIgnored weak var currentFlowColumn: FlowColumn?
    var currentFlowLayout: FlowLayout? {
        currentFlowColumn?.sections.first { $0.chapter == chapter }?.layout
    }
    /// The block at the top of the screen right now.
    var currentBlock: Int { topBlock }
    var chapters: [ChapterInfo] { content?.chapters ?? [] }
    var chapterTitle: String { chapters.indices.contains(chapter) ? chapters[chapter].title : "" }
    var hasNext: Bool { chapter + 1 < chapters.count }
    var hasPrevious: Bool { chapter > 0 }

    /// Progress through the whole book, 0...1: the chapters before this one, and how much of this one lies above
    /// the screen, counted in characters. With the end of the book on the screen it is all of it.
    var progress: Double {
        guard !chapters.isEmpty else { return 0 }
        if atBookEnd { return 1 }
        return min(share(before: chapter, within: fractionRead), 1)
    }

    /// The chapters' weights added up, each with those before it: where every chapter starts in the book.
    /// Chapters count alike when the book does not say how long they are.
    @ObservationIgnored private var weightsCache: (key: [Int], starts: [Double]) = ([], [])
    private var chapterStarts: [Double] {
        // Opened again (other files, other contents), the book loads its chapter anew.
        let key = [chapters.count, loadToken]
        if weightsCache.key == key { return weightsCache.starts }
        // A page with only a picture has no text to weigh; it still gets about a screen's worth.
        let known = chapters.contains { $0.weight > 0 }
        var starts = [0.0]
        for info in chapters { starts.append(starts[starts.count - 1] + (known ? Double(max(info.weight, 300)) : 1)) }
        weightsCache = (key, starts)
        return starts
    }

    /// The share of the book before a place in a chapter.
    private func share(before chapter: Int, within fraction: Double) -> Double {
        let starts = chapterStarts
        guard let total = starts.last, total > 0, starts.indices.contains(chapter + 1) else { return 0 }
        return (starts[chapter] + (starts[chapter + 1] - starts[chapter]) * fraction) / total
    }

    /// The chapter at a share of the book, and how far into it.
    private func place(atFraction fraction: Double) -> (chapter: Int, within: Double) {
        let starts = chapterStarts
        guard let total = starts.last, total > 0, chapters.count > 0 else { return (0, 0) }
        let target = min(max(fraction, 0), 1) * total
        let index = min(max((starts.lastIndex { $0 <= target } ?? 0), 0), chapters.count - 1)
        let length = starts[index + 1] - starts[index]
        return (index, length > 0 ? min((target - starts[index]) / length, 1) : 0)
    }

    /// The end of the chapter is on the screen.
    private(set) var endInSight = false
    /// The last line of the book is on the screen. The scrolling column tells it itself, since a short last
    /// chapter can be in sight while the chapter at the top is still an earlier one.
    private(set) var bookEndInSight = false
    private var atBookEnd: Bool { bookEndInSight || (endInSight && chapter == chapters.count - 1) }

    /// The scrolling column has the end of the book on the screen, or no longer has it.
    func noteBookEnd(_ seen: Bool) {
        guard bookEndInSight != seen else { return }
        bookEndInSight = seen
        if seen { save(.checkpoint) }
    }

    /// In a book of fixed pages, how far down its page the top of the screen is, 0...1; kept by the page reader,
    /// nil for a book of text.
    @ObservationIgnored var withinPage: Double?

    /// The page reader of a book of fixed pages, which knows what its screen shows: both pages of a spread, one half
    /// of a wide page, the height of the column in sight. Set by it; nil for a book of text.
    @ObservationIgnored weak var pageScreen: PageReaderModel?

    /// How much of the chapter lies above the first line on the screen, in characters.
    private var fractionRead: Double {
        if let withinPage { return withinPage }
        let starts = blockStarts
        guard let total = starts.last, total > 0, starts.indices.contains(topBlock) else {
            return blocks.isEmpty ? 0 : Double(topBlock) / Double(blocks.count)
        }
        let inBlock = min(currentOffset, starts[min(topBlock + 1, starts.count - 1)] - starts[topBlock])
        return Double(starts[topBlock] + max(inBlock, 0)) / Double(total)
    }

    /// Where each block of the chapter starts, in characters, with the chapter's length last.
    @ObservationIgnored private var startsCache: (key: [Int], starts: [Int]) = ([], [])
    private var blockStarts: [Int] {
        let key = [chapter, blocks.count, loadToken]
        if startsCache.key == key { return startsCache.starts }
        var starts = [0]
        starts.reserveCapacity(blocks.count + 1)
        for block in blocks { starts.append(starts[starts.count - 1] + (block.plainText as NSString).length) }
        startsCache = (key, starts)
        return starts
    }

    /// The chapter's text, one block a line, for VoiceOver over the scrolling column. Made once per chapter.
    @ObservationIgnored private var textCache: (key: [Int], text: String) = ([], "")
    var chapterText: String {
        let key = [chapter, blocks.count, loadToken]
        if textCache.key == key { return textCache.text }
        let text = blocks.map(\.plainText).joined(separator: "\n")
        textCache = (key, text)
        return text
    }

    /// A place in the chapter, as the first character of a block plus an offset into it.
    private func block(atFraction fraction: Double, in blocks: [Block]) -> (block: Int, offset: Int) {
        let lengths = blocks.map { ($0.plainText as NSString).length }
        let total = lengths.reduce(0, +)
        guard total > 0 else { return (0, 0) }
        var target = Int(Double(total) * min(max(fraction, 0), 1))
        for (index, length) in lengths.enumerated() {
            if target < length || index == lengths.count - 1 {
                let plain = blocks[index].plainText as NSString
                let offset = min(target, length)
                return (index, offset < plain.length ? plain.rangeOfComposedCharacterSequence(at: offset).location : offset)
            }
            target -= length
        }
        return (0, 0)
    }

    /// Goes to a share of the whole book, as the book's scroll bar is let go there.
    func go(toFraction fraction: Double) async {
        guard !chapters.isEmpty else { return }
        let (index, within) = place(atFraction: fraction)
        let loaded = await blocks(of: index)
        let spot = block(atFraction: within, in: loaded)
        let title = chapters[index].title
        await go(to: ReadingPosition(chapter: index, block: spot.block, fractionInChapter: within, chapterTitle: title, offset: spot.offset))
    }

    /// The chapter at a share of the whole book, for the label shown while the scroll bar is dragged.
    func chapterTitle(atFraction fraction: Double) -> String {
        guard !chapters.isEmpty else { return "" }
        return chapters[place(atFraction: fraction).chapter].title
    }

    /// Opens the book's content at its place. The shelf opens it while the cover turns and the reader asks again
    /// when it appears: a second call while the first runs waits for it, so the book is never opened twice.
    func open() async {
        await opening.run(0) { [weak self] in await self?.openOnce() }
    }

    private func openOnce() async {
        guard content == nil, let book else { return }
        let sources = store.fileSources(for: book)
        let mode = book.pageSettings?.layout ?? .original, scattered = PageDefaults.shared.scatteredText
        do {
            let (opened, canAdapt) = try await Task.detached(priority: .userInitiated) {
                let read = try LibraryStore.open(sources)
                return (read.laidOut(mode, files: sources.map(\.file), scatteredText: scattered), read.adaptable)
            }.value
            openedFiles = sources.map(\.file)
            adaptable = canAdapt
            content = opened
            runningLines = nil
            contentToken += 1
            fonts = FontBook(content: opened, scope: pictureScope)
            let handedOver = startPlace
            let place = startPlace ?? book.position
            startPlace = nil
            openedAt = handedOver
            if handedOver != nil, startIsJump {
                // Back (⌘[) returns to where the reader was in the book, or to its start when it was never read.
                let before = book.position ?? ReadingPosition(chapter: 0, block: 0, fractionInChapter: 0)
                jumps.record(leaving: before)
                jumped = true
                // The strip of the search inside the book, with its way back to the saved place. The find is not
                // saved as the place until the reader reads there (`reading`), so closing the book at once keeps it.
                search.returnPlace = before
            }
            let start = place?.resolvedChapter(in: opened.chapters) ?? 0
            await show(start, at: .saved(place))
            if let handedOver, startIsJump, let words = startQuery, !words.isEmpty {
                startQuery = nil
                search.query = words
                search.options = SearchOptions()
                search.scope = .whole
                search.run(in: self, landing: (handedOver.chapter, handedOver.block, handedOver.offset ?? 0))
            }
            // Opened at another device's place (the offer to continue, Handoff): the paragraph shows where.
            if let handedOver { liftParagraph(at: handedOver) }
            // The library changed the files while they were being read; the content follows them now.
            if self.book?.files != openedFiles { await filesChanged() }
        } catch {
            failure = String(localized: "This book could not be opened. The file may be damaged.")
        }
    }

    /// The library changed the files of this book while it is open: a chapter was renamed, the contents were cut
    /// again, a file was added or split off. New titles are taken in place; when the chapters themselves moved,
    /// the book opens again at the place the library kept for it.
    func filesChanged() async {
        guard let content, let book, book.files != openedFiles else { return }
        let files = book.files
        let sameParts = files.map(\.id) == openedFiles.map(\.id) && files.map(\.options) == openedFiles.map(\.options)
            && files.map(\.chapterCount) == openedFiles.map(\.chapterCount)
        let sameChapters = sameParts && zip(files, openedFiles).allSatisfy {
            $0.hiddenLeading == $1.hiddenLeading && $0.hiddenTrailing == $1.hiddenTrailing
        }
        let fresh: CombinedContent
        // Whether the book can be shown Adapted, found again with new parts (a file of pages added or split off).
        var canAdapt = adaptable
        if sameParts {
            fresh = CombinedContent(parts: content.parts, files: files)
        } else {
            let sources = store.fileSources(for: book)
            let mode = book.pageSettings?.layout ?? .original, scattered = PageDefaults.shared.scatteredText
            guard let opened = try? await Task.detached(priority: .userInitiated, operation: {
                let read = try LibraryStore.open(sources)
                return (read.laidOut(mode, files: sources.map(\.file), scatteredText: scattered), read.adaptable)
            }).value else { return }
            fresh = opened.0
            canAdapt = opened.1
        }
        // A later change came in while this one was being read; that one opens the book instead.
        guard self.book?.files == files else { return }
        let opened = openedFiles
        // The reader's place on screen, in the chapters as they were opened.
        let live = heardPlace ?? ReadingPosition(chapter: chapter, block: topBlock, fractionInChapter: fractionRead,
                                                chapterTitle: chapterTitle, offset: currentOffset)
        openedFiles = files
        adaptable = canAdapt
        self.content = fresh
        // The running lines were found in the old files' pages, and would keep them open.
        runningLines = nil
        guard !sameChapters else { return }
        // A translation made over the old chapters is made again over the new ones.
        if translated != nil {
            endTranslation()
            translationWork.rebuild?()
        }
        contentToken += 1
        cache.removeAll()
        textChanged = true
        bookTables = nil
        // Finds were counted in the old chapters.
        search.reset()
        fonts = FontBook(content: fresh, scope: pictureScope)
        // The chapter is the library's, moved to the new files; the reader's own place on screen refines it only when
        // its file chapter is that same chapter. A title never decides.
        let place = FileChapterMap.place(saved: self.book?.position.map { places?.shown($0) ?? $0 }, live: live, opened: opened, files: files)
        let target = place.map { min(max($0.chapter, 0), max(fresh.chapters.count - 1, 0)) } ?? 0
        if heardPlace != nil { heardPlace = place }
        await show(target, at: .saved(place))
        narrator.textChanged()
    }

    /// Shows the book Original (its pages) or Adapted (their text set by the reader), for this book only; the choice
    /// is kept with the book and goes to the reader's other devices.
    func setLayout(_ mode: PageLayoutMode) async {
        guard adaptable, let book else { return }
        var settings = book.pageSettings ?? PageSettings()
        settings.layout = mode
        store.setPageSettings(settings, for: bookID)
        await applyLayout()
    }

    /// Opens the content again as the book's choice of Original or Adapted and the app's setting for text over drawings
    /// say, when they differ from what is on screen (a choice here, from another device, or in Settings). The same
    /// chapters either way: the place stays on the same character (Adapted to Original: on its page, as far down it
    /// as the line it is on).
    func applyLayout() async {
        guard adaptable, let content, let book, book.files == openedFiles else { return }
        let mode = book.pageSettings?.layout ?? .original
        let fresh = content.laidOut(mode, files: openedFiles, scatteredText: PageDefaults.shared.scatteredText)
        guard fresh.parts.map({ ObjectIdentifier($0 as AnyObject) }) != content.parts.map({ ObjectIdentifier($0 as AnyObject) })
                || fresh.isAdapted != content.isAdapted else { return }
        // The place on screen as the library keeps it, which both views find.
        var place = ReadingPosition(chapter: chapter, block: topBlock, fractionInChapter: fractionRead, chapterTitle: chapterTitle,
                                    snippet: snippet, offset: currentOffset, char: anchor.char)
        place = stored(place)
        place = places?.stored(place) ?? place
        // The voice's words are in the text shown now: the translation's while the book is read in one.
        let old = content, layer = translated, rules = pageRules
        if let heardPlace {
            let original = layer?.original(heardPlace) ?? heardPlace
            self.heardPlace = PageReflowPlaces.voicePlace(original, from: old, to: fresh, rules: rules)
        }
        // A translation was made over the text shown Adapted: Original shows pages, and Adapted again is new text.
        let translatedBefore = translated != nil
        if translatedBefore { endTranslation() }
        self.content = fresh
        runningLines = nil
        contentToken += 1
        cache.removeAll()
        openingCut = OpeningHandover()
        textChanged = true
        bookTables = nil
        search.reset()
        fonts = FontBook(content: fresh, scope: pictureScope)
        if fresh.pageBook == nil { withinPage = nil }
        await show(chapter, at: .saved(place))
        // The voice goes on from its own word, found in the new view: out of the translation, kept as Original, then
        // shown as the new view shows it.
        narrator.textMoved { chapter, block, offset in
            let own = layer?.originalOffset(chapter: chapter, block: block, offset: offset) ?? offset
            let spoken = ReadingPosition(chapter: chapter, block: block, fractionInChapter: 0, offset: own)
            let shown = PageReflowPlaces.voicePlace(spoken, from: old, to: fresh, rules: rules)
            return (block: shown.block, offset: shown.offset ?? 0)
        }
        if translatedBefore, fresh.pageBook == nil { translationWork.rebuild?() }
    }

    /// Gives a chapter the reader's own title; an empty one brings back the title from the book.
    func rename(chapter index: Int, to title: String) {
        store.renameChapter(book: bookID, chapter: index, title: title)
    }

    enum Landing {
        case top, end
        case saved(ReadingPosition?)
    }

    /// The blocks of a chapter, from the cache or read now.
    func blocks(of index: Int) async -> [Block] {
        if let cached = cache[index] { return cached }
        guard let content, content.chapters.indices.contains(index) else { return [] }
        let rules = pageRules, token = contentToken
        // The text shown: the translation while the book is read in one.
        let layer = translated
        let source: any BookContent = layer ?? content
        let loaded = await Task.detached(priority: .userInitiated) {
            ((try? source.blocks(inChapter: index)) ?? []).map { $0.applying(rules) }
        }.value
        // The rules changed while the chapter was read (a sync): it is read again with the new
        // ones, never kept or shown in the old. So is a chapter read while the translation was switched, or while the
        // content itself was replaced (Original and Adapted, new files).
        guard pageRules == rules, layer === translated, token == contentToken else { return await blocks(of: index) }
        if rulesRead == nil { rulesRead = rules }
        remember(loaded, for: index)
        return loaded
    }

    /// The blocks of a chapter as the voice reads them. In a book of pages with `skippingRunningLines`, the running
    /// heads, running feet and page numbers of the page are made blanks of the same length (`RunningLines`), so the
    /// voice passes over them while every place in the text stays where it is; the page on screen is not touched.
    func spokenBlocks(of index: Int, skippingRunningLines: Bool) async -> [Block] {
        guard skippingRunningLines, let content, content.chapters.indices.contains(index), let pages = content.pageBook,
              pages.hasText else { return await blocks(of: index) }
        let finder: RunningLines
        if let known = runningLines, known.identity == pages.identity {
            finder = known.finder
        } else {
            finder = RunningLines(pages: pages)
            runningLines = (pages.identity, finder)
        }
        let rules = pageRules, token = contentToken
        // Nil when the running lines could not be found (a page near it failed to read): the page is then read
        // whole rather than not at all.
        let loaded = await Task.detached(priority: .userInitiated) { () -> [Block]? in
            let text: String?
            do { text = try finder.spokenText(ofPage: index) } catch { return nil }
            guard let text, !text.isEmpty else { return [] }
            return [Block.paragraph([TextRun(text)]).applying(rules)]
        }.value
        guard pageRules == rules, token == contentToken else {
            return await spokenBlocks(of: index, skippingRunningLines: skippingRunningLines)
        }
        guard let loaded else { return await blocks(of: index) }
        return loaded
    }

    /// Lets the running lines found for the voice go, and with them the pages they hold; the next page read finds
    /// them again.
    func releaseRunningLines() { runningLines = nil }

    /// The blocks of a chapter if they are already read.
    func cachedBlocks(of index: Int) -> [Block]? { cache[index] }

    private func remember(_ blocks: [Block], for index: Int) {
        // The chapter just read stays with the window, since a far jump enters it while the current chapter is still
        // the old one; the far ones fall into the budget.
        cache.keep(ChapterCache.window(around: chapter, count: chapters.count).union([index]))
        cache.set(blocks, for: index, cost: ChapterCache.cost(of: blocks))
    }

    /// Layouts of the new text, the old ones let go (`textChanged`).
    private func renewLayouts() {
        textChanged = false
        textEpoch += 1
        layouts = Self.makeLayouts()
        columns = Self.makeColumns()
        shelf = Self.makeShelf()
    }

    private static func makeLayouts() -> CostCache<ChapterLayoutKey, AnyObject> {
        CostCache(limit: ProcessMemory.budget(share: 96, lower: 8 << 20, upper: 64 << 20))
    }

    private static func makeColumns() -> ChapterColumns {
        ChapterColumns(limit: ProcessMemory.budget(share: 96, lower: 8 << 20, upper: 64 << 20))
    }

    private static func makeShelf() -> LayoutShelf {
        LayoutShelf(limit: ProcessMemory.budget(share: 96, lower: 8 << 20, upper: 64 << 20))
    }

    /// The window of chapters kept moves with the chapter being read.
    private func moveWindow() {
        cache.keep(ChapterCache.window(around: chapter, count: chapters.count))
    }

    /// Names the book's pictures in the shared picture cache: the same files opened again find their pictures there.
    private var pictureScope: String { "\(bookID)-\(openedFiles.hashValue)" }

    /// Reads the chapters on both sides of the current one, so crossing into them never waits.
    func preloadNeighbours() {
        moveWindow()
        let around = [chapter + 1, chapter - 1].filter { chapters.indices.contains($0) && !cache.contains($0) }
        guard !around.isEmpty else { return }
        Task {
            for index in around { _ = await blocks(of: index) }
            cacheToken += 1
        }
    }

    /// The reader has moved into another chapter by itself (scrolling on, turning a page): it becomes the
    /// current one without reloading the view.
    func enter(_ index: Int, blocks known: [Block]? = nil, topBlock block: Int, offset: Int = 0) {
        // While the text is being read anew a column's own blocks may be the old words: only blocks read again count.
        guard index != chapter, let loaded = cache[index] ?? (textChanged ? nil : known) else { return }
        if !cache.contains(index) { remember(loaded, for: index) }
        chapter = index
        blocks = loaded
        topBlock = block
        currentOffset = offset
        openedAtEnd = false
        screenEnd = nil
        endInSight = false
        bookEndInSight = false
        screenStart = nil
        selectedHighlight = nil
        save(.checkpoint)
        preloadNeighbours()
        findMark()
        clock?.ping()
        translationFocus(force: true)
    }

    /// Shows a chapter at a place. A jump (`jump`) within the chapter on screen keeps its layout: the pages or the
    /// column only move to the place; anything else loads the chapter anew.
    func show(_ index: Int, at place: Landing = .top, jump: Bool = false) async {
        guard let content, content.chapters.indices.contains(index) else { return }
        let route = jump ? JumpRoute.route(target: index, current: chapter, laidOut: !blocks.isEmpty, pageBook: content.pageBook != nil)
                         : .reload
        let loaded = route == .inPlace ? blocks : await blocks(of: index)
        if route == .reload {
            chapter = index
            blocks = loaded
            // The new text is in place: it is laid out in layouts of its own. A cut under the old
            // words that lands after this writes into the old ones, which nothing reads any more.
            if textChanged { renewLayouts() }
        }
        // The exact character the place names, found again even when the file or the text settings changed.
        var offset = 0
        switch place {
        case .top: landing = 0
        case .end:
            // Going back into a chapter opens its last page, and the place is "past the chapter's text": saved,
            // synced and handed off so, each device opens its own last page of the chapter, and no layout writes a
            // page start in its stead. The reader's first turn makes it a page start again.
            landing = max(0, loaded.count - 1)
            offset = loaded.isEmpty ? 0 : Int.max
        case .saved(let position):
            // A kept place of a book shown Adapted is an Original one: it is found on the same character; read in
            // translation, in the paragraph that translates it.
            if let found = position.map({ shownAnchor(places?.shown($0) ?? $0, chapter: index, in: loaded) }) {
                landing = found.block
                offset = found.offset
            } else {
                landing = 0
            }
        }
        topBlock = landing
        currentOffset = offset
        if case .end = place { openedAtEnd = true } else { openedAtEnd = false }
        // In a book of fixed pages, how far down the page the place is: the page reader goes there, and the
        // place saved below is already this one.
        if content.pageBook != nil {
            if case .saved(let position?) = place, position.resolvedChapter(in: content.chapters) == index {
                withinPage = position.withinPage
            } else {
                withinPage = 0
            }
        }
        if route == .inPlace { placeToken += 1 } else { loadToken += 1 }
        screenEnd = nil
        endInSight = false
        bookEndInSight = false
        screenStart = nil
        selectedHighlight = nil
        save(.checkpoint)
        preloadNeighbours()
        findMark()
        translationFocus(force: true)
    }

    func next() async { if hasNext { await show(chapter + 1) } }
    func previous() async { if hasPrevious { await show(chapter - 1, at: .end) } }

    /// The reader moved the screen (a scroll, a turn, auto-scroll, the voice followed): the place is now the
    /// first fully visible character there, in canonical units. Layouts never call it. Writes are spaced out so
    /// scrolling stays smooth.
    func note(topBlock: Int, offset: Int = 0) {
        openedAtEnd = false
        self.topBlock = topBlock
        currentOffset = offset
        screenStart = nil
        save(.movement)
        findMark()
        clock?.ping()
        translationFocus()
    }

    /// Tells where the screen starts when it shows the place being kept from a little before it.
    func noteScreenStart(block: Int, offset: Int) {
        screenStart = (block, offset) < (topBlock, currentOffset) ? (block, offset) : nil
        findMark()
    }

    /// The first line on screen.
    var start: (block: Int, offset: Int) { screenStart ?? (topBlock, currentOffset) }

    /// Tells where the screen ends, so a bookmark anywhere on it is found.
    func noteScreenEnd(block: Int, offset: Int) {
        screenEnd = (block, offset)
        // The closing page after the last text page stands for the end too.
        let seen = block == .max || offset == .max
        if endInSight != seen {
            endInSight = seen
            // Reaching the end of the book is kept at once, so the shelf shows it read to the end.
            if seen, chapter == chapters.count - 1 { save(.checkpoint) }
        }
        findMark()
        translationFocus()
    }

    /// Marks the screen, or takes the mark away if it has one.
    func toggleBookmark() {
        guard let book, content != nil else { return }
        var marks = book.bookmarks
        if markHere != nil {
            // Every mark on the screen goes, so the ribbon is gone after one press.
            marks.removeAll(where: marksScreen())
        } else {
            // A page of a book of fixed pages keeps how far down it the screen is (the half of a wide page, the column's
            // height), so the mark lights on that screen only and a jump to it comes back there.
            let fraction = content?.pageBook != nil ? min(max(withinPage ?? 0, 0), 1)
                : blocks.isEmpty ? 0 : Double(start.block) / Double(blocks.count)
            let position = ReadingPosition(chapter: chapter, block: start.block, fractionInChapter: fraction,
                                           chapterTitle: chapterTitle, snippet: snippet(of: start.block, in: blocks), offset: start.offset,
                                           char: ChapterText.anchor(chapter: chapter, block: start.block, offset: start.offset, in: blocks,
                                                                    starts: blockStarts).char)
            marks.insert(stored(Bookmark(position: stored(position), text: excerpt())), at: 0)
        }
        store.setBookmarks(marks, for: bookID)
        findMark()
    }

    private func findMark() {
        let found = book?.bookmarks.first(where: marksScreen())
        if found?.id != markHere?.id { markHere = found }
    }

    /// Whether a bookmark lies on the screen: in a book of fixed pages on any page the page reader shows, at the height
    /// it shows (`PageReaderModel.shows`); else in the text from the first line to the end of the screen. An end left
    /// over from the screen before is not trusted: until the new one arrives only the exact line counts.
    private func marksScreen() -> (Bookmark) -> Bool {
        if let pageScreen, pageScreen.ready, content?.pageBook != nil {
            return { pageScreen.shows(page: $0.position.chapter, within: $0.position.withinPage) }
        }
        let start = start, end = screenEnd.flatMap { $0 > start ? $0 : nil }
        return { self.onScreen($0, from: start, to: end) }
    }

    /// The bookmarks as the text on screen shows them (Adapted: in its blocks), for the list of marks; the library
    /// keeps them as Original.
    var shownBookmarks: [Bookmark] { (book?.bookmarks ?? []).map { shown($0) } }

    /// Whether a bookmark (kept in the original's terms) lies on the screen shown: Adapted, in its blocks; read in
    /// translation, at its paragraph's translation.
    private func onScreen(_ mark: Bookmark, from start: (block: Int, offset: Int), to end: (block: Int, offset: Int)?) -> Bool {
        var visible = shown(mark)
        guard let translated, visible.position.chapter == chapter else { return visible.lies(inChapter: chapter, from: start, to: end) }
        visible.position = translated.shownPlace(visible.position)
        return visible.lies(inChapter: chapter, from: start, to: end)
    }

    private var snippet: String { snippet(of: topBlock, in: blocks) }

    private func snippet(of block: Int, in blocks: [Block]) -> String {
        blocks.indices.contains(block) ? String(blocks[block].plainText.prefix(48)) : ""
    }

    // MARK: Highlights

    /// The highlights as the text on screen shows them (Adapted: in its blocks); the library keeps them as Original.
    var highlights: [Highlight] {
        guard let places else { return book?.highlights ?? [] }
        return (book?.highlights ?? []).map(places.shown)
    }

    /// The highlights of the chapters open in the reader, as the text on screen shows them: the chapter being read, its
    /// neighbours, the chapters of the column and any other whose text is loaded. Shown Adapted, each highlight is
    /// found in its page's blocks, which reads the page when it is not at hand; the marks drawn on every pass ask only
    /// for these, never for every page of the book with one.
    private var openHighlights: [Highlight] {
        let all = book?.highlights ?? []
        guard let places, !all.isEmpty else { return all }
        var open = ChapterCache.window(around: chapter, count: chapters.count)
        if let sections = currentFlowColumn?.sections { open.formUnion(sections.map(\.chapter)) }
        return all.filter { open.contains($0.chapter) || cache.contains($0.chapter) }.map(places.shown)
    }

    /// A bookmark kept by the library as the text on screen shows it, and one made on screen as the library keeps it.
    private func shown(_ mark: Bookmark) -> Bookmark { places?.shown(mark) ?? mark }
    private func stored(_ mark: Bookmark) -> Bookmark { places?.stored(mark) ?? mark }

    /// The place on screen as the library keeps it (Original for a book shown Adapted): what goes to other devices.
    var storedHere: ReadingPosition {
        let place = heardPlace.map(stored) ?? here
        return places?.stored(place) ?? place
    }
    var selected: Highlight? {
        // Only the one picked out is mapped to the text on screen.
        guard let id = selectedHighlight, let mark = book?.highlights.first(where: { $0.id == id }) else { return nil }
        return places?.shown(mark) ?? mark
    }

    /// The highlight that holds a character of the text, the innermost when two overlap.
    func highlight(at spot: TextSpot) -> Highlight? {
        shownHighlights
            .filter { $0.chapter == spot.chapter }
            .filter { mark in spot.source.range(of: mark).map { NSLocationInRange(spot.index, $0) } ?? false }
            .min { $0.length < $1.length }
    }

    func select(_ id: UUID?) {
        if selectedHighlight != id { selectedHighlight = id }
    }

    /// Highlights the sentence around a character in `colour` and picks it out; a sentence already highlighted
    /// is picked out as it is.
    func highlightSentence(at spot: TextSpot, colour: Int) {
        if let known = highlight(at: spot) { select(known.id); return }
        guard book != nil, let sentence = spot.source.sentence(at: spot.index) else { return }
        let chapterBlocks = spot.chapter == chapter ? blocks : (cachedBlocks(of: spot.chapter) ?? [])
        let title = chapters.indices.contains(spot.chapter) ? chapters[spot.chapter].title : ""
        let fraction = chapterBlocks.isEmpty ? 0 : Double(sentence.block) / Double(chapterBlocks.count)
        // The sentence's start is canonical (`LineSource.sentence(at:)`), so a jump to the highlight puts its line first.
        let exact = chapterBlocks.isEmpty ? nil
            : ChapterText.anchor(chapter: spot.chapter, block: sentence.block, offset: sentence.start, in: chapterBlocks).char
        let position = ReadingPosition(chapter: spot.chapter, block: sentence.block, fractionInChapter: fraction, chapterTitle: title,
                                       snippet: snippet(of: sentence.block, in: chapterBlocks), offset: sentence.start, char: exact)
        // Made on a translation, it is kept on the original's words it stands for.
        let made = Highlight(position: position, length: sentence.length, text: sentence.text, colour: colour)
        let mark = translated?.original(made) ?? made
        store.setHighlights([places?.stored(mark) ?? mark] + (book?.highlights ?? []), for: bookID)
        select(mark.id)
    }

    func changeSelected(_ change: (inout Highlight) -> Void) {
        guard let id = selectedHighlight else { return }
        update(id, change)
    }

    func update(_ id: UUID, _ change: (inout Highlight) -> Void) {
        // The kept highlights: only their colour and note change here.
        var marks = book?.highlights ?? []
        guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
        change(&marks[index])
        store.setHighlights(marks, for: bookID)
    }

    func removeHighlight(_ id: UUID) {
        store.setHighlights((book?.highlights ?? []).filter { $0.id != id }, for: bookID)
        if selectedHighlight == id { selectedHighlight = nil }
    }

    /// The book's rules for the page, as the chapters in the cache were read with.
    var pageRules: [TextReplacement] { (book?.replacements ?? []).filter { $0.enabled && $0.scope == .book && !$0.find.isEmpty } }

    func setReplacements(_ rules: [TextReplacement]) {
        store.setReplacements(rules, for: bookID)
        rulesChanged()
    }

    /// The book's replacement rules changed, here or by sync: applied at once. The chapters are
    /// read again with the new rules and laid out anew, the index's builds of the old text are dropped, and the place is
    /// kept exactly: the reader's own character, not the page's first line. Blocks keep their numbers when words are
    /// replaced, so the block and offset find it; the words in it may have changed, so no snippet is asked to match.
    func rulesChanged() {
        let rules = pageRules
        guard content != nil, let read = rulesRead, rules != read else { return }
        rulesRead = nil
        // Pages the shelf cut for the opening were cut from the old words.
        openingCut = OpeningHandover()
        cache.removeAll()
        textChanged = true
        bookTables = nil
        narrator.textChanged()
        LineIndex.shared.rulesChanged(bookID)
        let place = ReadingPosition(chapter: chapter, block: topBlock, fractionInChapter: fractionRead, chapterTitle: chapterTitle,
                                    offset: currentOffset)
        let opened = openedAtEnd
        Task {
            #if DEBUG
            // For a test run: the chapter is read again slowly with the new rules ("-uiTestRulesReloadDelay <seconds>"),
            // as a big chapter is, so a cut under way under the old rules lands before the reload.
            if UITestMode.isOn, let delay = Double(CommandLine.value(after: "-uiTestRulesReloadDelay") ?? "") {
                try? await Task.sleep(for: .seconds(delay))
            }
            #endif
            await show(chapter, at: .saved(place))
            // A chapter entered from its end still shows its last page.
            if opened { openedAtEnd = true }
        }
    }

    /// The page index has every chapter's table at the reader's width and look: the pages are numbered for the book.
    func setBookTables(_ tables: BookTables?) {
        if let tables, tables.book != bookID || tables.rules != pageRules || translated != nil { return }
        bookTables = tables
        bookTablesGeneration += 1
    }

    /// Counts the book tables handed over, so the numbers made from them are made again.
    private(set) var bookTablesGeneration = 0

    func removeBookmark(_ id: UUID) {
        guard let book else { return }
        store.setBookmarks(book.bookmarks.filter { $0.id != id }, for: bookID)
        findMark()
    }

    /// Counts trips to finds, so a slow one started before a later one does not land after it.
    @ObservationIgnored private var trip = 0

    /// Goes to a find of the search. A find already on the screen is shown where it is. In a scrolling column a
    /// find near the start of its paragraph is shown with the whole paragraph; a page shows the find itself.
    func go(to hit: SearchHit, wholeParagraph: Bool) async {
        trip += 1
        let mine = trip
        _ = await blocks(of: hit.chapter)
        guard mine == trip else { return }
        // A find in a translation goes where it stands in the original, the terms every place is taken in.
        let kept = translated?.original(hit) ?? hit
        if hit.chapter == chapter {
            // The screen is compared in the terms it shows; the lift takes a kept place.
            let place = (hit.block, hit.offset)
            let end = screenEnd.flatMap { $0 > start ? $0 : nil }
            if place >= start, let end, place < end {
                liftParagraph(at: ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, offset: kept.offset))
                return
            }
        }
        let title = chapters.indices.contains(hit.chapter) ? chapters[hit.chapter].title : ""
        // Near the start of its paragraph the find is shown with the whole paragraph, so what leads to it is in sight.
        let offset = wholeParagraph && hit.offset < 300 ? 0 : kept.offset
        await go(to: ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, chapterTitle: title, offset: offset))
        // A page of a book of fixed pages is shown whole, so the lines of the find itself lift on it.
        if content?.pageBook != nil, mine == trip {
            liftParagraph(at: ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, offset: hit.offset))
        }
    }

    /// The accepted position stays current until the reader moves or the voice starts again.
    func prepareContinuation(at position: ReadingPosition) {
        if !shows(position) { recordJump() }
        stopRestTimer()
        if autoSpeed > 0 { stopAutoScroll() }
        heardPlace = nil
        manualReadStart = nil
        reading = false
        jumped = false
        jumpToShow = false
        toldPlace = nil
        if narrator.speaking { narrator.stop() }
    }

    /// Jumps to a bookmark, highlight, search result or previous place.
    func go(to position: ReadingPosition) async {
        jumped = true
        readerMoved()
        recordJump()
        let target = position.resolvedChapter(in: chapters)
        await show(target, at: .saved(position), jump: true)
        liftParagraph(at: position)
    }

    // MARK: Translation

    /// What the translation keeps going while it is on.
    struct TranslationWork {
        var updates: Task<Void, Never>?
        var apply: Task<Void, Never>?
        var applyDue = ContinuousClock.now
        var focusLater: Task<Void, Never>?
        var lastFocus = ContinuousClock.now - .seconds(1)
        /// Blocks whose translation came in and is not in the text on screen yet, by chapter.
        var arrived: [Int: Set<Int>] = [:]
        /// Makes the translation again over new files (`filesChanged`); set by whoever made it.
        var rebuild: (() -> Void)?

        mutating func cancel() {
            updates?.cancel()
            apply?.cancel()
            focusLater?.cancel()
            updates = nil
            apply = nil
            focusLater = nil
            arrived = [:]
        }
    }

    var translating: Bool { translated != nil }

    /// What the book's text can do here: translated too where Apple's translator is and Settings › Features has
    /// "Translate books" on (`ReadingTranslation.offered`). A book of pages shown as its pages (Original) is not text
    /// that flows: shown Adapted, it is.
    var textCapabilities: ReaderCapabilities {
        #if os(iOS) || os(macOS)
        ReadingTranslation.capabilities(hasTranslator: content?.pageBook == nil,
                                        featureOn: Features.shared.isOn(.textTranslation))
        #else
        ReadingTranslation.capabilities(hasTranslator: false, featureOn: false)
        #endif
    }

    #if os(iOS) || os(macOS)
    @ObservationIgnored private var madeTextTranslation: TextTranslationModel?

    /// The translation of the book's text: its switch, its languages and the translator. Made the first time
    /// it is asked for, while Settings › Features has "Translate books" on; turned off with the feature, the book is
    /// read as written again.
    func textTranslation(settings: AppSettings) -> TextTranslationModel? {
        guard Features.shared.isOn(.textTranslation), content != nil else {
            if madeTextTranslation != nil || translated != nil {
                madeTextTranslation = nil
                Task { await setTranslation(nil) }
            }
            return nil
        }
        if let madeTextTranslation { return madeTextTranslation }
        let made = TextTranslationModel(reader: self, settings: settings)
        madeTextTranslation = made
        return made
    }
    #endif

    /// The book's text as the reader shows it: the translation while it is read in one.
    var textContent: (any BookContent)? { translated ?? content }

    /// Makes the translation again over new files when they change under it.
    func onTranslationLost(_ rebuild: (() -> Void)?) { translationWork.rebuild = rebuild }

    /// A place on the text shown, in the terms it is kept in: the original's while the book is read in translation.
    private func stored(_ place: ReadingPosition) -> ReadingPosition {
        guard let translated else { return place }
        var made = translated.original(place)
        // Past the chapter's text, the place stays past it: no character of either text names it.
        if place.offset == .max {
            made.char = nil
            made.fractionInChapter = place.fractionInChapter
        }
        return made
    }

    /// A kept place (in the original's terms) as it is found in the text shown.
    private func shownAnchor(_ position: ReadingPosition, chapter index: Int, in loaded: [Block]) -> TextAnchor {
        if let translated { return translated.shownAnchor(for: position) }
        return position.resolvedAnchor(in: loaded, chapter: index)
    }

    /// The highlights as drawn on the text shown: over the translation where a passage's paragraph is translated.
    var shownHighlights: [Highlight] {
        guard let translated else { return openHighlights }
        return openHighlights.map { mark in
            let known = mark.chapter == chapter ? blocks : cachedBlocks(of: mark.chapter)
            return translated.shown(mark, block: known.flatMap { $0.indices.contains(mark.block) ? $0[mark.block] : nil })
        }
    }

    /// Whether a block of the text shown is still the original while the book is read in translation: the voice
    /// waits for its translation, and the page shows it waiting.
    func voiceWaits(chapter: Int, block: Int) -> Bool {
        guard let translated else { return false }
        return translated.isWaiting(chapter: chapter, block: block) || translationWork.arrived[chapter]?.contains(block) == true
    }

    /// Whether a block shown is waiting for its translation, for the page to show it so.
    func waitsForTranslation(chapter: Int, block: Int) -> Bool {
        translated?.isWaiting(chapter: chapter, block: block) ?? false
    }

    /// Shows the book in translation (`layer`), or as written (nil), at the same place: the place is taken in the
    /// original's terms and found again in the new text. The voice goes on from where it was.
    func setTranslation(_ layer: TranslatedContent?) async {
        guard layer !== translated, let content else { return }
        // A book of pages shown as its pages has no flowing text to show translated (it is, shown Adapted).
        if layer != nil, content.pageBook != nil { return }
        let place = here
        let atEnd = openedAtEnd
        let old = translated
        if let heardPlace {
            let original = old?.original(heardPlace) ?? heardPlace
            self.heardPlace = layer?.shownPlace(original) ?? original
        }
        translationWork.cancel()
        old?.flush()
        translated = layer
        // The book as written keeps no paragraph lines (they are kept for translations coming in): stopped before the
        // text is set again, so no chapter set from here holds the cache.
        if layer == nil { fonts.stopKeepingParagraphLines() }
        cache.removeAll()
        textChanged = true
        bookTables = nil
        openingCut = OpeningHandover()
        search.reset()
        // The voice's sentence in the new text: an offset in a translated paragraph is the translation's.
        narrator.textChanged { chapter, block, offset in
            let original = old?.originalOffset(chapter: chapter, block: block, offset: offset) ?? offset
            return layer?.shownOffset(chapter: chapter, block: block, offset: original) ?? original
        }
        if let layer { listen(to: layer) }
        await show(chapter, at: .saved(place))
        if atEnd { openedAtEnd = true }
    }

    /// Lets the translation go: the book is read as written again from the next chapter read.
    private func endTranslation() {
        translationWork.cancel()
        translated?.flush()
        translated = nil
        fonts.stopKeepingParagraphLines()
    }

    /// Takes the translations as they come in.
    private func listen(to layer: TranslatedContent) {
        translationWork.updates = Task { [weak self] in
            for await update in layer.updates() {
                guard let self, self.translated === layer else { return }
                guard !update.blocks.isEmpty else { continue }
                self.translationWork.arrived[update.chapter, default: []].formUnion(update.blocks)
                // What is on screen, or what the voice is to read, is taken at once; what lies ahead is gathered a
                // little longer, so the column is laid out again less often.
                let first = self.start.block, last = self.screenEnd.map { max($0.block, first) } ?? first + 8
                let near = update.chapter == self.chapter && update.blocks.contains { $0 >= first - 1 && $0 <= last + 1 }
                let voice = self.narrator.voicePlace.map { $0.chapter == update.chapter && update.blocks.contains($0.block) } ?? false
                self.applySoon(after: near || voice ? .milliseconds(200) : .milliseconds(1200))
            }
        }
    }

    /// Takes what came in a moment later, so arrivals close together are taken at once; never while the reader's
    /// hand moves the column.
    private func applySoon(after delay: Duration = .milliseconds(250)) {
        let due = ContinuousClock.now + delay
        if translationWork.apply != nil {
            guard due < translationWork.applyDue else { return }
            translationWork.apply?.cancel()
        }
        translationWork.applyDue = due
        translationWork.apply = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.translationWork.apply = nil
            if self.handHoldsText {
                self.applySoon(after: .milliseconds(300))
                return
            }
            await self.applyArrived()
        }
    }

    /// The translations that came in go into the text: the chapters are read again, the one on screen is laid out
    /// again in place (`textToken`), and the voice reads on in the new words. The place is the same character: an
    /// offset in a paragraph that was shown as written is mapped into its translation.
    func applyArrived() async {
        guard let layer = translated, !translationWork.arrived.isEmpty else { return }
        let changed = translationWork.arrived
        translationWork.arrived = [:]
        for index in changed.keys { cache.remove(index) }
        if changed.keys.contains(where: { abs($0 - chapter) <= 1 }) {
            while true {
                let index = chapter
                let loaded = await blocks(of: index)
                guard translated === layer else { return }
                guard chapter == index else { continue }
                blocks = loaded
                break
            }
            // The place on screen, taken after the wait: the paragraph it is in now, mapped into its translation.
            if changed[chapter]?.contains(topBlock) == true, currentOffset != .max {
                currentOffset = layer.shownOffset(chapter: chapter, block: topBlock, offset: currentOffset)
            }
            screenStart = nil
            screenEnd = nil
            // The paragraphs that stay as they were keep their lines (`ParagraphLineCache`): only the ones that came in
            // are set again. The first time, the columns set so far are handed over, so this layout already finds them.
            if fonts.paragraphLines == nil {
                let near = columns.keys.filter { abs($0.chapter - chapter) <= 1 }.compactMap { columns[$0] }
                fonts.keepParagraphLines().adopt(near)
            }
            renewLayouts()
            textToken += 1
        }
        narrator.translationArrived(changed) { chapter, block, offset in
            layer.shownOffset(chapter: chapter, block: block, offset: offset)
        }
    }

    /// Tells the translation where the screen and the voice are, so it translates around them first and a step
    /// ahead that grows with the speed of reading. Spaced out while the text moves; the last move is always told.
    func translationFocus(force: Bool = false) {
        guard let translated, !blocks.isEmpty else { return }
        let now = ContinuousClock.now
        if !force, now - translationWork.lastFocus < .milliseconds(150) {
            guard translationWork.focusLater == nil else { return }
            translationWork.focusLater = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled else { return }
                self.translationWork.focusLater = nil
                self.translationFocus(force: true)
            }
            return
        }
        translationWork.lastFocus = now
        let first = start
        let last = screenEnd.map { $0.block == .max ? blocks.count - 1 : $0.block } ?? first.block
        let voice = narrator.voicePlace.map { BlockRef(chapter: $0.chapter, block: $0.block) }
        translated.focus(TranslationFocus(first: BlockRef(chapter: chapter, block: max(first.block, 0)),
                                          last: BlockRef(chapter: chapter, block: max(min(last, blocks.count - 1), first.block)),
                                          voice: voice, voiceRate: narrator.charactersPerSecond))
    }

    // MARK: Paragraph lift

    /// The paragraph lifted after the last jump (`ParagraphLift`), drawn by the page on screen once it has settled.
    private(set) var lifts = ParagraphLiftState()
    /// Drops a lift the page did not start in time.
    @ObservationIgnored private var liftExpiry: Task<Void, Never>?

    /// The lift the page may start now.
    var lift: ParagraphLift? { lifts.pending() }

    /// Lifts the paragraph that holds a place: the glass plate lifts, hovers and settles once the page shown holds
    /// the place (Reduce Motion: a fading tint). Every jump calls it; asking again for the paragraph already lifting
    /// changes nothing.
    func liftParagraph(at position: ReadingPosition) {
        guard let content else { return }
        let target = position.resolvedChapter(in: content.chapters)
        let known = target == chapter ? blocks : cachedBlocks(of: target) ?? []
        // The paragraph the place names, found again the way the page finds the place.
        let position = places?.shown(position) ?? position
        let block = known.isEmpty ? position.block : shownAnchor(position, chapter: target, in: known).block
        // A page of a book of fixed pages lifts the lines of the character named (a find), or else its top band.
        // The closing page is kept past its text (`Int.max`), which names no character: its top band lifts.
        let offset = content.pageBook != nil ? position.offset.flatMap { $0 > 0 && $0 != .max ? $0 : nil } : nil
        guard lifts.request(chapter: target, block: block, offset: offset) else { return }
        liftExpiry?.cancel()
        liftExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ParagraphLift.wait))
            guard !Task.isCancelled else { return }
            self?.lifts.expire()
        }
    }

    func liftStarted(_ number: Int) { lifts.started(number) }
    func liftEnded(_ number: Int) { lifts.ended(number) }

    /// The words the screen starts with: up to a hundred characters, ending on a whole word. Read in translation,
    /// the original's words at the same place, as the bookmark keeps them in the library.
    private func excerpt() -> String {
        var blocks = blocks
        var start = start
        if let translated, let original = translated.originalBlocks(inChapter: chapter), original.count == blocks.count {
            start.offset = translated.originalOffset(chapter: chapter, block: start.block, offset: start.offset)
            blocks = original
        }
        var text = ""
        var index = max(start.block, 0), skip = max(start.offset, 0)
        while index < blocks.count, text.count < 120 {
            // The offset counts UTF-16 units of the block's own text.
            let plain = blocks[index].plainText as NSString
            let rest = skip < plain.length ? plain.substring(from: plain.rangeOfComposedCharacterSequence(at: skip).location) : ""
            if !rest.isEmpty { text += (text.isEmpty ? "" : " ") + rest }
            index += 1
            skip = 0
        }
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > 100 else { return flat }
        var cut = String(flat.prefix(100))
        // A word cut short is dropped, unless it is long enough to be recognised.
        if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < 9 { cut = String(cut[..<space]) }
        return cut + "…"
    }

    enum PositionSave {
        case movement, checkpoint, stop
    }

    func save(_ reason: PositionSave) {
        guard let content else { return }
        // Opening the book, or coming back to it, is not reading: the place stays as it was saved.
        if heardPlace != nil {
            // A paused voice was flushed synchronously. A stale screen must not then replace it or count paused time.
            guard narrator.speaking, !narrator.paused else { return }
        } else {
            guard reading || autoSpeed > 0 else { return }
        }
        let now = Date.now
        let saving = reason != .movement || now.timeIntervalSince(lastSave) > 3
        // The reading rule hears of places more often than they are saved: twice a second while scrolling.
        let telling = placeShown != nil && (reason != .movement || jumpToShow || now.timeIntervalSince(lastShown) >= 0.5)
        guard saving || telling else { return }
        // A file edit can renumber chapters before the open reader reloads them.
        guard book?.files == openedFiles else { return }
        var place: ReadingPosition
        if let heardPlace {
            place = stored(heardPlace)
        } else {
            let fraction = atBookEnd && chapter == chapters.count - 1 ? 1 : fractionRead
            place = ReadingPosition(chapter: chapter, block: topBlock, fractionInChapter: fraction,
                                    chapterTitle: chapterTitle, snippet: snippet, offset: currentOffset, char: anchor.char)
            place.bookFraction = progress
            place = stored(place)
        }
        if telling {
            lastShown = now
            // The voice and auto-scroll move the text themselves: their time counts whatever the dwell.
            let driven = heardPlace != nil || autoSpeed > 0
            let how = ShownHow(voice: driven, image: content.pageBook != nil, jump: jumpToShow)
            // Scrolled, but the place told last is still on the screen: the same page, one stay.
            let told = !driven && !jumpToShow && toldPlace.map(shows) == true ? toldPlace! : place
            toldPlace = told
            jumpToShow = false
            placeShown?(places?.stored(told) ?? told, how)
        }
        guard saving else { return }
        lastSave = now
        // A book shown Adapted keeps Original places: its other modes and devices find the same character.
        if let places { place = places.stored(place) }
        store.savePosition(place, for: bookID, checkpoint: reason != .stop)
        #if DEBUG
        if UITestMode.isOn { savedForTests = "\(place.chapter):\(place.block):\(place.offset.map { $0 == .max ? "end" : String($0) } ?? "-")" }
        #endif
        let jump = jumped
        jumped = false
        let confirmed = reason == .stop && heardPlace == nil && manualReadStart.map { $0 != screenLocation } == true
        if confirmed { manualReadStart = nil }
        placeSaved?(jump, confirmed)
        if heardPlace == nil, reason != .stop { armRest(after: restInterval) }
    }

    /// Arms the one-shot timer that publishes the place once the page has rested; each saved place arms it anew.
    private func armRest(after delay: TimeInterval) {
        restTimer?.cancel()
        guard placeRested != nil else { return }
        restTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.rested()
        }
    }

    /// The timer ran out. A move since the last saved place (saves are spaced out) waits out the rest of the
    /// pause. While the voice plays or auto-scroll moves the text, their next saved place arms the timer again.
    private func rested() {
        restTimer = nil
        guard content != nil,
              let left = ReadingStops.restLeft(idleFor: idleFor, interval: restInterval,
                                               voicePlaying: narrator.speaking && !narrator.paused, autoScrolling: autoSpeed > 0)
        else { return }
        guard left <= 0 else {
            armRest(after: left)
            return
        }
        // The last turn may not be saved yet.
        save(.stop)
        restTimer?.cancel()
        restTimer = nil
        placeRested?()
    }

    /// The book closed: no timer outlives it.
    func stopRestTimer() {
        restTimer?.cancel()
        restTimer = nil
    }

    func finish() {
        store.setStatus(.finished, for: [bookID])
    }

    func image(_ path: String) -> Data? { content?.resource(at: path) }
}

/// Counts reading and listening time for an open book.
final class ReadingClock {
    static let idleLimit: TimeInterval = 10 * 60
    static let idleCredit: TimeInterval = 60
    static let flushInterval: TimeInterval = 30

    /// The clock whose reading time counts now.
    private static weak var counting: ReadingClock?
    /// Every clock still open, so they can all be stopped when the app quits.
    private static let open = NSHashTable<ReadingClock>.weakObjects()

    /// Ends every open clock and writes what they counted; for the app quitting.
    static func stopAll(at now: Date = .now) {
        for clock in open.allObjects { clock.stop(at: now) }
    }

    private let stats: ReadingStats
    private let book: Book.ID
    private let isOn: () -> Bool
    private weak var narrator: Narrator?
    /// The reader's last move, nil while the app is away or the book is closed.
    private var lastMove: Date?
    /// Since when the voice has been reading without a pause.
    private var listeningSince: Date?
    private var pendingRead: TimeInterval = 0
    private var pendingListen: TimeInterval = 0
    private var lastFlush = Date.now
    private var ticker: Task<Void, Never>?
    private var stopped = false
    /// Another clock took the turn; the time since this one's last move was spent with the other book.
    private var outOfTurn = false

    /// While the text moves by itself, all of its time is reading time.
    var autoScrolling = false {
        willSet { if newValue != autoScrolling { creditReading(until: .now) } }
    }

    init(stats: ReadingStats, book: Book.ID, narrator: Narrator, active: Bool, isOn: @escaping () -> Bool) {
        self.stats = stats
        self.book = book
        self.narrator = narrator
        self.isOn = isOn
        lastMove = active ? .now : nil
        Self.open.add(self)
        if active { claim(.now) }
        watchNarrator()
        narratorChanged()
        // Keeps counting long stretches without a move: auto-scroll, and listening with the screen off.
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.flushInterval))
                guard let clock = self else { return }
                clock.tick()
            }
        }
    }

    /// The reader did something with the book.
    func ping(at now: Date = .now) {
        guard !stopped else { return }
        claim(now)
        creditReading(until: now)
        if now.timeIntervalSince(lastFlush) >= Self.flushInterval { flush(now) }
    }

    /// The app came to the front or went away.
    func setActive(_ active: Bool, at now: Date = .now) {
        guard !stopped else { return }
        if active {
            if lastMove == nil { lastMove = now }
            claim(now)
        } else {
            creditReading(until: now)
            lastMove = nil
            release()
            flush(now, persist: true)
        }
    }

    /// The book is closed.
    func stop(at now: Date = .now) {
        guard !stopped else { return }
        creditReading(until: now)
        lastMove = nil
        if let since = listeningSince { pendingListen += now.timeIntervalSince(since) }
        listeningSince = nil
        release()
        flush(now, persist: true)
        stopped = true
        ticker?.cancel()
        Self.open.remove(self)
    }

    /// Takes the turn to count reading from the clock that had it.
    private func claim(_ now: Date) {
        guard Self.counting !== self else { return }
        Self.counting?.yieldTurn(now)
        Self.counting = self
        if outOfTurn {
            outOfTurn = false
            if lastMove != nil { lastMove = now }
        }
    }

    /// Another book is being read now: what was read here until this moment counts, nothing after it.
    private func yieldTurn(_ now: Date) {
        creditReading(until: now)
        outOfTurn = true
        flush(now)
    }

    private func release() {
        if Self.counting === self { Self.counting = nil }
    }

    private func creditReading(until now: Date) {
        guard !outOfTurn, let last = lastMove else { return }
        lastMove = now
        guard listeningSince == nil else { return }
        let gap = max(0, now.timeIntervalSince(last))
        pendingRead += autoScrolling || gap < Self.idleLimit ? gap : Self.idleCredit
    }

    private func tick(at now: Date = .now) {
        guard !stopped else { return }
        if autoScrolling { creditReading(until: now) }
        if let since = listeningSince {
            pendingListen += now.timeIntervalSince(since)
            listeningSince = now
        }
        flush(now)
    }

    private func watchNarrator() {
        guard let narrator else { return }
        withObservationTracking {
            _ = narrator.speaking
            _ = narrator.paused
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.narratorChanged()
                self?.watchNarrator()
            }
        }
    }

    private func narratorChanged(at now: Date = .now) {
        guard !stopped else { return }
        let reading = narrator.map { $0.speaking && !$0.paused } ?? false
        if reading, listeningSince == nil {
            creditReading(until: now)
            listeningSince = now
        } else if !reading, let since = listeningSince {
            pendingListen += now.timeIntervalSince(since)
            listeningSince = nil
            // Reading time starts again from here, not from the last move before the voice.
            if lastMove != nil { lastMove = now }
            flush(now)
        }
    }

    /// Hands the whole seconds to the statistics; the fractions wait for the next time.
    private func flush(_ now: Date, persist: Bool = false) {
        lastFlush = now
        let read = Int(pendingRead), listened = Int(pendingListen)
        pendingRead -= Double(read)
        pendingListen -= Double(listened)
        guard isOn() else { return }
        stats.add(seconds: read, listened: false, book: book, at: now)
        stats.add(seconds: listened, listened: true, book: book, at: now)
        if persist, read + listened > 0 { stats.saveNow() }
    }
}

/// What a chapter's pages were cut for: the pages the shelf cut for the picture of the open page are taken by the
/// page view only when it would cut exactly these (`ReaderModel.openingCut`).
nonisolated struct OpeningCutKey: Equatable, Sendable {
    /// The model's load: a chapter loaded again (other rules, other files) is cut again.
    var load: Int
    var chapter: Int
    var textSize: CGSize
    var spread: Bool
    var typography: Typography
    var atEnd: Bool
    var endsBook: Bool
}
