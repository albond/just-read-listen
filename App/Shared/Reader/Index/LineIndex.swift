import CoreText
import Foundation
import Library
import ReaderCore
import ReaderLayout
#if canImport(UIKit)
import BackgroundTasks
import UIKit
#else
import AppKit
#endif

/// The page index on this device: the line tables of every book's chapters kept on disk in Caches,
/// and the background pass that makes them.
@MainActor
final class LineIndex {
    static let shared = LineIndex()

    nonisolated static let processingTaskID = (Bundle.main.bundleIdentifier ?? "JustReadListen") + ".index"

    let store = LineIndexStore(root: LineIndex.root)
    let digests = FileDigestCache(root: LineIndex.root)

    /// Where the index lives. "-uiTestIndex cold": a test run starts with no stored index, emptied before the store
    /// opens it.
    private static let root: URL = {
        #if DEBUG
        if UITestMode.isOn, CommandLine.value(after: "-uiTestIndex") == "cold" {
            try? FileManager.default.removeItem(at: LineIndexStore.defaultRoot)
        }
        #endif
        return LineIndexStore.defaultRoot
    }()

    /// A book the reader has open, as the pass needs it.
    nonisolated struct OpenBook: @unchecked Sendable {
        var bookID: UUID
        var content: CombinedContent
        var rules: [TextReplacement]
        var fonts: FontBook
        var chapter: Int
        var width: CGFloat
        var typography: Typography
        var id: LineIndexStore.FileID
    }

    /// What the pass works on next.
    private enum Job {
        case open(OpenBook)
        case other(Book, LineIndexStore.FileID, [FileSource])
    }

    private weak var library: LibraryStore?
    private weak var settings: AppSettings?
    private var gate = IndexGate()
    /// The system gave time while the app is away (a processing task, the Mac's background activity).
    private var granted = false
    private var busyLayouts = 0
    private var wakers: [CheckedContinuation<Void, Never>] = []
    private var pass: Task<Void, Never>?
    private var openBooks: [UUID: OpenBook] = [:]
    private var digestsByBook: [UUID: (files: [BookFile], digest: Data)] = [:]
    /// Files finished this launch (content + key): the pass does not look at them again.
    private var finished: Set<String> = []
    /// Open books' files whose pass went over every chapter this launch, the tables gathered for the reader. Apart
    /// from `finished`: a file the other-books pass found complete before the book opened still has its tables
    /// gathered once it is open (book-wide page numbers). Each with the replacement rules the pass went over: a rule
    /// that changed while the book was closed (a sync) finds no open book to clear this, and the pass runs again once
    /// the book is open with its new rules.
    private var finishedOpen: [String: [TextReplacement]] = [:]
    private var environment = LayoutEnvironment()
    /// The text width the reader last settled on: other books are set at it.
    private var lastWidth: CGFloat?
    private var observers: [any NSObjectProtocol] = []
    private var memory: MemoryPressure.Registration?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var isIdle = true
    /// Served tables that a full layout set otherwise (the per-launch verification).
    private(set) var canaryMismatches = 0
    /// Lines shaped from a stored table that were not what it says (the runtime self-check).
    private(set) var checkFailures = 0
    #if os(macOS)
    private var scheduler: NSBackgroundActivityScheduler?
    #endif

    private init() {}

    /// Readers with a book open, by book: they are given the book's tables once the pass has them all.
    private var readers: [UUID: Weak<ReaderModel>] = [:]
    /// The latest settled layout handed over for each book (`shown`), counted up as each comes in and when the book
    /// closes: an older one that finishes its awaits later, or one for a book closed meanwhile, does not make the book
    /// the open one.
    private var shownTickets: [UUID: Int] = [:]
    /// The open books' tables the pass collected this launch, by file and key: handed to a reader that opens the book
    /// again at the same width and look.
    private var collected: [String: BookTables] = [:]
    /// Keys whose served tables were checked by a full layout this launch.
    private var verified: Set<String> = []

    private var enabled: Bool {
        guard let settings else { return false }
        #if DEBUG
        // A test run indexes as the app does, unless it says "-uiTestIndex off".
        if UITestMode.isOn, CommandLine.value(after: "-uiTestIndex") == "off" { return false }
        #endif
        return settings.lineIndex
    }

    // MARK: Starting

    /// Starts the index for the app: called once at launch, before the launch ends (the processing task is
    /// registered here).
    func configure(library: LibraryStore, settings: AppSettings) {
        guard self.library == nil else { return }
        self.library = library
        self.settings = settings
        lastWidth = Self.readLastWidth()
        refreshEnvironment()
        gate.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        gate.thermal = ProcessInfo.processInfo.thermalState.rawValue
        let center = NotificationCenter.default
        func watch(_ name: Notification.Name, _ change: @escaping @MainActor (LineIndex) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.poke()
                }
            })
        }
        watch(.NSProcessInfoPowerStateDidChange) { $0.gate.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        watch(ProcessInfo.thermalStateDidChangeNotification) { $0.gate.thermal = ProcessInfo.processInfo.thermalState.rawValue }
        #if canImport(UIKit)
        gate.active = UIApplication.shared.applicationState == .active
        watch(UIApplication.didBecomeActiveNotification) { $0.gate.active = true }
        watch(UIApplication.willResignActiveNotification) { index in
            index.gate.active = false
            index.scheduleProcessing()
        }
        watch(UIAccessibility.boldTextStatusDidChangeNotification) { $0.refreshEnvironment() }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.processingTaskID, using: .main) { task in
            MainActor.assumeIsolated { LineIndex.shared.run(processing: task) }
        }
        #else
        gate.active = NSApplication.shared.isActive
        watch(NSApplication.didBecomeActiveNotification) { $0.gate.active = true }
        watch(NSApplication.didResignActiveNotification) { $0.gate.active = false }
        scheduleMacActivity()
        #endif
        watch(NSLocale.currentLocaleDidChangeNotification) { $0.refreshEnvironment() }
        // A font installed or removed can change the lines of a book set in its own fonts.
        watch(Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)) { $0.refreshEnvironment() }
        let store = store
        memory = MemoryPressure.shared.register {
            Task { @MainActor in
                let open = LineIndex.shared.openBooks.values.first?.id.content
                await store.memoryWarning(keeping: open)
            }
        }
        pass = Task.detached(priority: .background) { await LineIndex.shared.loop() }
    }

    private func refreshEnvironment() {
        #if canImport(UIKit)
        environment = LayoutEnvironment(boldText: UIAccessibility.isBoldTextEnabled)
        #else
        environment = LayoutEnvironment()
        #endif
    }

    /// A setting or a condition changed: the pass looks again, and so does the pass that keeps the books' texts for
    /// the shelf's search (`TextIndex`), which goes by the same conditions.
    func poke() {
        let waiting = wakers
        wakers = []
        waiting.forEach { $0.resume() }
        TextIndex.shared.poke()
    }

    /// The conditions the background passes go by now (Low Power Mode, heat, the app in front or given time, the open
    /// book laying out), with this pass's own switch and write failures left out.
    var conditions: IndexGate {
        var conditions = gate
        if granted { conditions.active = true }
        conditions.enabled = true
        conditions.writeFailed = false
        return conditions
    }

    /// True while this pass is setting chapters: the text pass waits for it, so the two never heat the device together.
    var isWorking: Bool {
        guard !isIdle else { return false }
        var now = conditions
        now.enabled = enabled
        return now.pause == nil
    }

    /// The digest of a book's content (its files' bytes and how each is opened), read once per file at background
    /// priority and remembered by name, size and date.
    func contentDigest(of book: Book) async -> Data? { await digest(of: book) }

    // MARK: The reader

    /// The open book is laying out its text: the pass starts no chapter until it is done.
    func layoutBegan() {
        busyLayouts += 1
        gate.openBookBusy = true
    }

    func layoutEnded() {
        busyLayouts = max(busyLayouts - 1, 0)
        gate.openBookBusy = busyLayouts > 0
        if busyLayouts == 0 { poke() }
    }

    /// The stored table of a chapter of the open book at a width and look, when the index has one for exactly this
    /// text. Never waits for the book's file to be read: until its digest is known (it is taken
    /// in the background beside the first opening) there is no table. A table served here is checked once per launch
    /// and key by setting the chapter in full in the background (`verify`).
    func storedTable(_ model: ReaderModel, chapter: Int, blocks: [Block], width: CGFloat, typography: Typography) async -> LineTable? {
        // A book read in translation is laid out from its translation, which no stored table is of.
        guard enabled, width > 40, !blocks.isEmpty, !model.translating, let book = model.book, let content = model.content, content.pageBook == nil,
              content.chapters.indices.contains(chapter) else { return nil }
        guard let digest = await knownDigest(of: book) else { return nil }
        let key = LayoutFingerprint(width: width, typography: typography, environment: environment)
        let id = LineIndexStore.FileID(content: digest, key: key)
        let hash = await Self.hash(blocks)
        let ref = LineIndexStore.ChapterRef(file: id, chapterCount: content.chapters.count, chapter: chapter, hash: hash)
        // A file whose line failed its check is gone before anything is read from it again.
        await drops[id.name]?.value
        guard let table = await store.table(ref, book: book.id.uuidString) else { return nil }
        if !verified.contains(id.name) {
            verified.insert(id.name)
            verify(ref, served: table, blocks: blocks, width: width, typography: typography, fonts: model.fonts)
        }
        return table
    }

    /// A line shaped from a stored table was not what the table says: the file goes, and is built again.
    func checkFailed(_ model: ReaderModel, width: CGFloat, typography: Typography) {
        checkFailures += 1
        #if DEBUG
        if UITestMode.isOn { model.indexCheckFailuresForTests = checkFailures }
        #endif
        guard let book = model.book, let known = digestsByBook[book.id], known.files == book.files else { return }
        let digest = known.digest
        let id = LineIndexStore.FileID(content: digest, key: LayoutFingerprint(width: width, typography: typography, environment: environment))
        finished.remove(passKey(id))
        finishedOpen[passKey(id)] = nil
        let store = store
        drops[id.name] = Task { await store.drop(id) }
    }

    /// Files being dropped after a failed check, by name: a reader asking for a table waits for the drop.
    private var drops: [String: Task<Void, Never>] = [:]

    /// The per-launch verification: the chapter a served table belongs to is set in full
    /// at background priority, yielding as the pass does; a table that is not what the full layout makes is dropped with
    /// its file and the fresh one stored.
    private func verify(_ ref: LineIndexStore.ChapterRef, served: LineTable, blocks: [Block], width: CGFloat, typography: Typography,
                        fonts: FontBook) {
        let store = store
        Task.detached(priority: .background) {
            guard await LineIndex.shared.admitted() else { return }
            let made = IndexedChapter.make(chapter: ref.chapter, blocks: blocks, width: width, typography: typography, fonts: fonts)
            guard made.complete, !Task.isCancelled else { return }
            guard made.table != served else { return }
            await LineIndex.shared.noteMismatch()
            await store.drop(ref.file)
            await store.store(ref, table: made.table, segmentCount: made.segmentCount, complete: true, final: true)
        }
    }

    private func noteMismatch() { canaryMismatches += 1 }

    /// The book's replacement rules changed (here or by sync): builds of its old text are dropped, its tables for page
    /// numbers too, and the pass looks at it again with the new rules.
    func rulesChanged(_ bookID: UUID) {
        guard let open = openBooks[bookID] else { return }
        let store = store
        Task { await store.cancelBuilds(content: open.id.content) }
        collected = collected.filter { $0.value.book != bookID }
        finished.remove(passKey(open.id))
        finishedOpen[passKey(open.id)] = nil
        if let model = readers[bookID]?.value { openBooks[bookID]?.rules = model.pageRules }
        poke()
    }

    /// The reader laid out `chapter` of the open book for its window. Only a layout for a settled window (`final`) is
    /// stored or pinned. A column made from a stored table is that table already.
    func shown(_ model: ReaderModel, chapter: Int, column: ChapterLines, blocks: [Block], final: Bool, situation: String) {
        guard enabled, column.isComplete, column.width > 40, !model.translating, let book = model.book, let content = model.content,
              content.pageBook == nil, content.chapters.indices.contains(chapter) else { return }
        let width = column.width, typography = column.typography, environment = environment
        let fonts = model.fonts, count = content.chapters.count, store = store
        readers[model.bookID] = Weak(model)
        let bookID = model.bookID
        var ticket: Int?
        if final {
            shownTickets[bookID, default: 0] &+= 1
            ticket = shownTickets[bookID]
        }
        Task {
            guard let digest = await self.digest(of: book) else { return }
            let key = LayoutFingerprint(width: width, typography: typography, environment: environment)
            let id = LineIndexStore.FileID(content: digest, key: key)
            let hash = await Self.hash(blocks)
            let ref = LineIndexStore.ChapterRef(file: id, chapterCount: count, chapter: chapter, hash: hash)
            let book = book.id.uuidString
            if !column.isGiven, await store.table(ref, book: book) == nil {
                await store.store(ref, table: column.table, segmentCount: column.segments.count, complete: true, final: final, book: book)
                // On disk now, not at the pass's next keep: the pass may wait for the open book's layouts for many
                // seconds, and a process ended before then lost the chapter on screen.
                if final { await store.flush() }
            }
            guard final else { return }
            await store.pin(id, situation: situation)
            // The book closed, or a newer settled layout came in, while this one waited: that one decides.
            guard shownTickets[bookID] == ticket else { return }
            #if DEBUG
            if UITestMode.isOn { model.indexedWidthForTests = String(format: "%.0f", Double(width)) }
            #endif
            await store.setInUse([id])
            guard shownTickets[bookID] == ticket else { return }
            if lastWidth != width {
                lastWidth = width
                Self.writeLastWidth(width)
            }
            // The book's rules as they are now, not as they were when this chapter was laid out: a rule that came in
            // while the digest was taken (a sync) found no open book to change, and the pass must not go
            // over the old text in its place.
            let rules = model.pageRules
            openBooks = [model.bookID: OpenBook(bookID: model.bookID, content: content, rules: rules, fonts: fonts, chapter: chapter, width: width,
                                                typography: typography, id: id)]
            // The book's tables at this width were collected already: the pages are numbered for the book at once.
            if let known = collected[id.name], known.rules == rules { model.setBookTables(known) }
            poke()
        }
    }

    /// The digest of a book's content if it is known already: this launch, or from the file digests kept on disk
    /// (`files.json`, found by each file's size and date, the file never read). Otherwise it is taken now in the
    /// background and the answer is nil, so opening a book never waits for its file to be read.
    private func knownDigest(of book: Book) async -> Data? {
        if let known = digestsByBook[book.id], known.files == book.files { return known.digest }
        if let library {
            let sources = library.fileSources(for: book)
            var parts: [(digest: Data, options: String)] = []
            for source in sources {
                guard let digest = await digests.known(of: source.url) else { break }
                parts.append((digest, Self.options(of: source.file)))
            }
            if !sources.isEmpty, parts.count == sources.count {
                let digest = ContentDigest.book(parts)
                digestsByBook[book.id] = (book.files, digest)
                return digest
            }
        }
        Task { _ = await digest(of: book) }
        return nil
    }

    /// How a file is opened, as a book's content digest counts it.
    private static func options(of file: BookFile) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let options = (try? encoder.encode(file.options)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "\(options)|\(file.hiddenLeading)|\(file.hiddenTrailing)"
    }

    /// The reader closed its book: the pass goes on to other books. A reader that is not the one the index knows for
    /// the book (a new reader of the same book laid out before the old one went away) leaves the book open.
    func closed(_ bookID: UUID, model: ReaderModel?) {
        if let known = readers[bookID]?.value, let model, known !== model { return }
        // A settled layout still waiting for the book's digest does not open it again.
        shownTickets[bookID, default: 0] &+= 1
        readers[bookID] = nil
        guard openBooks[bookID] != nil else { return }
        openBooks[bookID] = nil
        Task { await store.flush(force: true) }
        poke()
    }

    @concurrent
    nonisolated private static func hash(_ blocks: [Block]) async -> Data { ChapterHash.of(blocks) }

    /// The digest of a book's content: its files' bytes with how each is opened, read once per file at background
    /// priority and remembered by name, size and date.
    private func digest(of book: Book) async -> Data? {
        if let known = digestsByBook[book.id], known.files == book.files { return known.digest }
        guard let library else { return nil }
        #if DEBUG
        // A test run can take the digest slowly for the book as it was before the synced rule ("-uiTestIndexDigestDelay
        // <seconds>" with "-uiTestSyncRuleFind <find>"), as a big file is read: the layouts made after the rule reach the
        // index first, the opening's layout last.
        if UITestMode.isOn, let delay = Double(CommandLine.value(after: "-uiTestIndexDigestDelay") ?? ""),
           let find = CommandLine.value(after: "-uiTestSyncRuleFind"), !book.replacements.contains(where: { $0.find == find }) {
            try? await Task.sleep(for: .seconds(delay))
        }
        #endif
        let sources = library.fileSources(for: book)
        var parts: [(digest: Data, options: String)] = []
        for source in sources {
            guard let digest = await digests.digest(of: source.url) else { return nil }
            parts.append((digest, Self.options(of: source.file)))
        }
        let digest = ContentDigest.book(parts)
        digestsByBook[book.id] = (book.files, digest)
        return digest
    }

    // MARK: The pass

    /// Waits until the pass may start a chapter; false when it is to stop.
    func admitted() async -> Bool {
        while !Task.isCancelled {
            var conditions = gate
            conditions.enabled = enabled
            if granted { conditions.active = true }
            conditions.writeFailed = await store.isPaused
            if conditions.pause == nil { return true }
            await sleep(retry: conditions.pause == .writeFailed ? .seconds(60) : nil)
        }
        return false
    }

    /// Sleeps until poked, or until `retry` has passed.
    private func sleep(retry: Duration? = nil) async {
        let timer = retry.map { delay in
            Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.poke()
            }
        }
        await withCheckedContinuation { wakers.append($0) }
        timer?.cancel()
    }

    private func setIdle(_ idle: Bool) {
        guard isIdle != idle else { return }
        isIdle = idle
        if idle {
            let waiting = idleWaiters
            idleWaiters = []
            waiting.forEach { $0.resume() }
        }
    }

    /// Resumes once the pass has nothing left to do.
    func untilIdle() async {
        if isIdle { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func loop() async {
        while !Task.isCancelled {
            guard await admitted() else { return }
            if let job = await nextJob() {
                setIdle(false)
                await run(job)
            } else {
                setIdle(true)
                await sleep()
            }
        }
    }

    private func passKey(_ id: LineIndexStore.FileID) -> String { id.name }

    private func nextJob() async -> Job? {
        for book in openBooks.values where finishedOpen[passKey(book.id)] != book.rules {
            return .open(book)
        }
        guard let settings, settings.indexAllBooks, let library, let width = lastWidth else { return nil }
        let open = Set(openBooks.keys)
        let candidates = library.books.filter { book in
            !open.contains(book.id) && !book.files.isEmpty && book.files.allSatisfy { $0.format.kind == .text }
        }
        let order = IndexOrder.books(candidates.map { (id: $0.id, status: $0.status, opened: $0.lastRead) })
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        for bookID in order {
            guard let book = byID[bookID], let digest = await digest(of: book) else { continue }
            let rank = IndexOrder.rank(book.status)
            await store.setRank(content: digest, rank: rank)
            // The book's language is known only once it is opened; until then its key is checked after opening.
            if let known = languages[book.id] {
                let typography = settings.typography(ink: CGColor(gray: 0, alpha: 1), language: known)
                let id = LineIndexStore.FileID(content: digest, key: LayoutFingerprint(width: width, typography: typography, environment: environment))
                if finished.contains(passKey(id)) { continue }
                if await store.isComplete(id) {
                    finished.insert(passKey(id))
                    continue
                }
                // The index is full of books read before this one: the rest wait (they come in priority order).
                guard await store.hasRoom(forRank: rank) else { return nil }
                return .other(book, id, library.fileSources(for: book))
            }
            let placeholder = LineIndexStore.FileID(content: digest, key: LayoutFingerprint(width: width, typography: Typography(), environment: environment))
            // A book that could not be opened is not tried again this launch.
            if finished.contains(passKey(placeholder)) { continue }
            guard await store.hasRoom(forRank: rank) else { return nil }
            return .other(book, placeholder, library.fileSources(for: book))
        }
        return nil
    }

    /// Books' languages as their files say, learnt when the pass opened them.
    private var languages: [UUID: String?] = [:]

    private func run(_ job: Job) async {
        switch job {
        case .open(let book):
            let tables = TableCollector()
            await index(content: book.content, rules: book.rules, fonts: book.fonts, id: book.id, bookID: book.bookID,
                        order: IndexOrder.chapters(current: book.chapter, count: book.content.chapters.count),
                        width: book.width, typography: book.typography, collect: tables)
            // Every chapter's table at the reader's width and look, whether or not all of them could be written: the
            // reader numbers its pages for the whole book.
            if let all = tables.all(count: book.content.chapters.count) {
                let known = BookTables(book: book.bookID, width: book.width, look: ChapterTableKey(chapter: 0, width: book.width,
                                                                                                    typography: book.typography).typography,
                                       tables: all, rules: book.rules)
                collected[book.id.name] = known
                if openBooks[book.bookID]?.id == book.id { readers[book.bookID]?.value?.setBookTables(known) }
            }
        case .other(let book, var id, let sources):
            guard let settings, let width = lastWidth else { return }
            guard let content = await Self.open(sources) else {
                finished.insert(passKey(id))
                return
            }
            let language = content.metadata.language
            let firstLook = languages[book.id] == nil
            languages[book.id] = language
            let typography = settings.typography(ink: CGColor(gray: 0, alpha: 1), language: language)
            id = LineIndexStore.FileID(content: id.content, key: LayoutFingerprint(width: width, typography: typography, environment: environment))
            if firstLook, await store.isComplete(id) {
                finished.insert(passKey(id))
                return
            }
            let rules = book.replacements.filter { $0.enabled && $0.scope == .book && !$0.find.isEmpty }
            await index(content: content, rules: rules, fonts: FontBook(content: content, scope: "index-\(book.id)"), id: id, bookID: book.id,
                        order: Array(content.chapters.indices), width: width, typography: typography)
        }
    }

    @concurrent
    nonisolated private static func open(_ sources: [FileSource]) async -> CombinedContent? {
        try? LibraryStore.open(sources)
    }

    /// Sets the chapters of one book at one key on every core, skipping those stored with the same text. True when
    /// every chapter was looked at and the tables are written.
    @discardableResult
    private func index(content: CombinedContent, rules: [TextReplacement], fonts: FontBook, id: LineIndexStore.FileID, bookID: UUID,
                       order: [Int], width: CGFloat, typography: Typography, collect: TableCollector? = nil) async -> Bool {
        guard content.pageBook == nil else {
            finished.insert(passKey(id))
            finishedOpen[passKey(id)] = rules
            return false
        }
        let work = PassWork(store: store, reader: ChapterReader(content: content, rules: rules), fonts: fonts, id: id,
                            count: content.chapters.count, book: bookID.uuidString, width: width, typography: typography, collect: collect)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let stopped = Flag()
        let open = collect != nil
        #if DEBUG
        // A test run can slow the pass down ("-uiTestIndexChapterDelay <seconds>" before each chapter) to change
        // something while it runs.
        let delay = UITestMode.isOn ? Double(CommandLine.value(after: "-uiTestIndexChapterDelay") ?? "") : nil
        #else
        let delay: Double? = nil
        #endif
        await ParallelIndex.run(order, width: { await LineIndex.shared.width(cores: cores) }, priority: .background, wait: {
            if let delay { try? await Task.sleep(for: .seconds(delay)) }
            let go = await LineIndex.shared.admitted()
            // The open book's pass stops once it is no longer what the reader shows: its rules changed (here or by
            // sync), its width or look changed, or it was closed. The pass then starts on what is current.
            let current = await LineIndex.shared.isCurrent(bookID: bookID, id: id, rules: rules, open: open)
            if !go || !current { stopped.set() }
            return go && current
        }, build: { await work.build($0) }, done: { await work.keep($0, $1) })
        let written = await store.flush(force: true)
        // Every chapter was looked at: done for this launch, written or not. A book whose files could not be written is
        // not set again and again while there is room on the disk; its tables stay in memory.
        if !stopped.isSet {
            finished.insert(passKey(id))
            if collect != nil { finishedOpen[passKey(id)] = rules }
        }
        return written && !stopped.isSet
    }

    private func width(cores: Int) -> Int { gate.width(cores: cores) }

    /// Whether a pass over a book is still wanted as it was started: always for another book; for the open book only
    /// while it is open at the same key with the same replacement rules.
    private func isCurrent(bookID: UUID, id: LineIndexStore.FileID, rules: [TextReplacement], open: Bool) -> Bool {
        guard open else { return true }
        guard let book = openBooks[bookID] else { return false }
        return book.id == id && book.rules == rules
    }

    // MARK: Time the system gives

    #if canImport(UIKit)
    /// Asks for time while charging when the app goes away with books still to set.
    private func scheduleProcessing() {
        guard enabled, !isIdle else { return }
        let request = BGProcessingTaskRequest(identifier: Self.processingTaskID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        try? BGTaskScheduler.shared.submit(request)
    }

    private func run(processing task: BGTask) {
        granted = true
        poke()
        let work = Task {
            // The pass runs on its own; the task ends once it has nothing left, or when the system takes the time back.
            try? await Task.sleep(for: .milliseconds(100))
            await untilIdle()
            granted = false
            await store.flush(force: true)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            Task { @MainActor in
                LineIndex.shared.granted = false
                work.cancel()
                await LineIndex.shared.store.flush(force: true)
                task.setTaskCompleted(success: false)
            }
        }
    }
    #else
    /// The Mac's background activity scheduler decides when the app, away from the front, may set books: on power
    /// and with the machine idle enough.
    private func scheduleMacActivity() {
        let activity = NSBackgroundActivityScheduler(identifier: Self.processingTaskID)
        activity.repeats = true
        activity.interval = 30 * 60
        activity.tolerance = 10 * 60
        activity.qualityOfService = .background
        activity.schedule { completion in
            Task { @MainActor in
                let index = LineIndex.shared
                guard index.enabled, !index.gate.active else { return completion(.finished) }
                index.granted = true
                index.poke()
                try? await Task.sleep(for: .milliseconds(100))
                while !index.isIdle, index.scheduler?.shouldDefer != true { try? await Task.sleep(for: .seconds(5)) }
                index.granted = false
                await index.store.flush(force: true)
                completion(index.scheduler?.shouldDefer == true ? .deferred : .finished)
            }
        }
        scheduler = activity
    }
    #endif

    // MARK: The width the reader last settled on

    private static var lastWidthURL: URL { LineIndexStore.defaultRoot.appending(path: "width.json") }

    private static func readLastWidth() -> CGFloat? {
        guard let data = try? Data(contentsOf: lastWidthURL), let value = try? JSONDecoder().decode(Double.self, from: data) else { return nil }
        return CGFloat(value)
    }

    private static func writeLastWidth(_ width: CGFloat) {
        guard let data = try? JSONEncoder().encode(Double(width)) else { return }
        try? data.write(to: lastWidthURL, options: .atomic)
    }
}

/// One book's share of the pass, away from the main actor: a chapter's blocks are read, hashed and set on whichever
/// core is free, and what was set is kept.
private nonisolated struct PassWork: Sendable {
    let store: LineIndexStore
    let reader: ChapterReader
    let fonts: FontBook
    let id: LineIndexStore.FileID
    let count: Int
    let book: String
    let width: CGFloat
    let typography: Typography
    /// Where the open book's tables are gathered, stored ones and new ones alike.
    let collect: TableCollector?

    /// The chapter set, or nil when it is stored already with the same text.
    @concurrent
    func build(_ chapter: Int) async -> IndexedChapter? {
        let blocks = await reader.blocks(chapter)
        let ref = LineIndexStore.ChapterRef(file: id, chapterCount: count, chapter: chapter, hash: ChapterHash.of(blocks))
        if let stored = await store.table(ref, book: book) {
            collect?.set(stored, for: chapter)
            return nil
        }
        let made = IndexedChapter.make(chapter: chapter, blocks: blocks, width: width, typography: typography, fonts: fonts)
        if made.complete { collect?.set(made.table, for: chapter) }
        return made
    }

    /// Keys of the pass come from a window that settled (the reader stores only those) or from the width it last
    /// settled on: final.
    @concurrent
    func keep(_ chapter: Int, _ made: IndexedChapter) async {
        let ref = LineIndexStore.ChapterRef(file: id, chapterCount: count, chapter: chapter, hash: made.hash)
        await store.store(ref, table: made.table, segmentCount: made.segmentCount, complete: made.complete, final: true, book: book)
        await store.flush()
    }
}

/// Reads a book's chapters one at a time for the pass, the replacement rules applied: the readers of the formats are
/// not made to be read from several threads at once, the line breaking that follows is.
private actor ChapterReader {
    let content: CombinedContent
    let rules: [TextReplacement]

    init(content: CombinedContent, rules: [TextReplacement]) {
        self.content = content
        self.rules = rules
    }

    func blocks(_ chapter: Int) -> [Block] {
        ((try? content.blocks(inChapter: chapter)) ?? []).applying(rules)
    }
}

/// The tables of a book's chapters as the pass meets them, from any core.
nonisolated final class TableCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var tables: [Int: LineTable] = [:]

    func set(_ table: LineTable, for chapter: Int) { lock.withLock { tables[chapter] = table } }

    /// Every chapter's table in order, or nil while one is missing.
    func all(count: Int) -> [LineTable]? {
        lock.withLock {
            let all = (0..<count).compactMap { tables[$0] }
            return all.count == count ? all : nil
        }
    }
}

/// The open book's line tables at one width and look, every chapter's: the pages are numbered for the
/// whole book from them.
nonisolated struct BookTables: @unchecked Sendable {
    var book: UUID
    var width: CGFloat
    /// The look of the text without ink or justification (`ChapterTableKey`).
    var look: Typography
    var tables: [LineTable]
    /// The replacement rules the chapters were read with.
    var rules: [TextReplacement]

    /// Whether these are the tables of pages cut at a width in a look of the text.
    func fit(width: CGFloat, typography: Typography) -> Bool {
        self.width == width && look == ChapterTableKey(chapter: 0, width: width, typography: typography).typography
    }
}

nonisolated final class Weak<Value: AnyObject> {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

private nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
