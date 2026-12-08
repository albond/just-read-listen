import FolderImport
import Formats
import Library
import ReaderCore
import ReaderLayout
import SwiftUI
import UniformTypeIdentifiers
import WatchLink

/// The library: covers or a list, remembered filters, selection and import.
struct ShelfView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(WatchedFolders.self) private var watched
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var opened: Book.ID?
    @State private var selecting = false
    @State private var selection: Set<Book.ID> = []
    @State private var importing: ImportKind?
    @State private var notice: ShelfNotice?
    /// Files that look like books already on the shelf, waiting for the reader to say whether they belong there.
    @State private var questions = SameBookQuestions()
    /// Files opened from other apps: gathered, asked about ("Add to Library" or "Just Open"), and viewed.
    @State private var opener = ExternalOpener()
    /// A library archive opened from Files or AirDrop, imported after a look at it.
    @State private var archiveImport = FolderImportModel()
    @Environment(ReadingStats.self) private var stats: ReadingStats?
    @State private var confirmRemove = false
    /// The books the removal question is about: the chosen ones, or one book through VoiceOver.
    @State private var removing: Set<Book.ID> = []
    /// Books the reader confirmed removing, being checked for devices on an older build (`RemoveCheck`).
    @State private var removeChecked: Set<Book.ID>?
    @State private var showRecentlyDeleted = false
    /// The book a long press has just chosen: the tap its release brings must not take it out again.
    @State private var heldBook: Book.ID?
    /// When the long press chose `heldBook`: its release tap comes within moments, a later tap is a deliberate one.
    @State private var heldAt = Date.distantPast
    @State private var showSettings = false
    #if os(tvOS)
    /// The choices of Apple TV's bar that are open: a menu in the bar does not open there (`tvToolbar`).
    @State private var tvChoices: TVBarChoices?
    #endif
    #if os(iOS) || os(visionOS) || os(tvOS)
    /// The part of Settings the sheet opens at: Sync from the sync line, the list from the Settings button.
    @State private var settingsAt: SettingsSection?
    #endif
    /// What the line over the books says of the sync; nil while nothing is wrong.
    @State private var syncNote: SyncNote?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flight: BookFlight?
    @State private var frames = CoverFrames()
    @State private var reading: ReaderModel?
    @State private var card: Book?
    /// The height of the Select bar with its margin, measured (64 pt at the standard text size).
    @State private var selectionBarHeight: CGFloat = 64
    @Environment(\.self) private var environment
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    /// The card a single click on a list row shows once the double-click time is over (`listClick`).
    @State private var pendingCard: Task<Void, Never>?
    #endif
    /// The shelf's width, which decides how much of the bar fits.
    @State private var width: CGFloat = 0
    /// The shelf's size, which with the fold decides where the chips and the bar go.
    @State private var shelfSize: CGSize = .zero

    /// On a shut foldable the bar stands on the right edge (the system puts it there) and the chips join it.
    private var controls: ControlPlacement { DuoControls.shared.placement(for: shelfSize) }

    enum ImportKind { case files, folder }

    /// The shelf keeps the order the reader saw from opening a book until it has been still for a while after Back:
    /// opening a book marks it as just read, and the shelf must not reshuffle under the cover lifting off, nor under
    /// the finger about to tap the next book (see `ShelfOrderHold`).
    @State private var orderHold = ShelfOrderHold()
    /// The shelf is scrolling.
    @State private var scrolling = false
    @Environment(\.scenePhase) private var scenePhase
    /// Lays out the covers in the grid and the list as one, so switching between them moves each cover to its place.
    @Namespace private var covers
    #if os(tvOS)
    /// The book the remote's focus is on; the shelf opens with it on the first book.
    @FocusState private var focusedBook: Book.ID?
    /// The width of the grid of covers, which the covers share (`TVShelf`).
    @State private var shelfWidth: CGFloat = 0
    #endif
    /// Memoizes filtered and sorted books so dragging `$settings.coverWidth` never re-filters or re-sorts the shelf.
    @State private var memo = ShelfMemo()
    /// The search through the text of every book, beside the search by title.
    @State private var textSearch = ShelfTextSearch()

    /// Sorted by series, the shelf is cut into runs of one series each, every run under its own heading.
    private var bySeries: Bool { settings.query.sort == .series }

    private var shelfItems: (visible: [Book], runs: [ShelfRun]) {
        memo.resolve(books: store.books, query: settings.query, hold: orderHold, bySeries: bySeries,
                     progress: { sync?.progress(of: $0) ?? $0.progress })
    }

    private var visible: [Book] { shelfItems.visible }
    /// The ids of `visible`, kept with it, so a body pass while the slider drags allocates nothing new.
    private var visibleIDs: [Book.ID] {
        _ = shelfItems
        return memo.ids
    }

    private var runs: [ShelfRun] { shelfItems.runs }

    /// Books that share their title and author with another and that no series sets apart.
    private var lookAlikes: Set<Book.ID> { memo.lookAlikes(store.books) }

    /// What of the bar fits the shelf's width now.
    private var fit: ShelfBarFit {
        ShelfBarFit.fitting(width: width, searchInBar: searchInBar,
                            more: offersRecentlyDeleted || offersRateApp, sync: offersSyncButton)
    }

    /// "More" is on the bar when something left the bar, or when it has Recently Deleted or "Please Rate our App".
    private var showsMore: Bool { fit > .everything || offersRecentlyDeleted || offersRateApp }

    /// "Please Rate our App" in "More" on iPhone and iPad, once the app's App Store id is set (on the Mac it is in
    /// the app menu).
    private var offersRateApp: Bool {
        #if os(iOS) || os(visionOS)
        !UITestMode.isOn && RateApp.url != nil
        #else
        false
        #endif
    }

    /// "Recently Deleted" in "More", while it holds books.
    private var offersRecentlyDeleted: Bool { !UITestMode.isOn && !store.recentlyDeleted.isEmpty }

    /// The Sync button on the bar, while the library syncs or folders are watched: it replaces
    /// "Sync Now" and "Check Folders Now".
    private var offersSyncButton: Bool {
        !UITestMode.isOn && sync?.offersButton(folders: !watched.folders.isEmpty) == true
    }

    /// The Sync button, opening Settings › Sync from its panel.
    private var syncButton: some View {
        #if os(iOS) || os(visionOS) || os(tvOS)
        SyncButton(openSettings: {
            settingsAt = .sync
            showSettings = true
        })
        #else
        SyncButton()
        #endif
    }

    /// On a phone the search field sits at the bottom of the screen, not in the bar.
    private var searchInBar: Bool {
        #if os(iOS) || os(visionOS)
        sizeClass != .compact
        #else
        true
        #endif
    }

    /// The shelf itself: the chips and the books, with the search.
    private var shelf: some View {
        @Bindable var settings = settings
        return ScrollView {
                if store.books.isEmpty {
                    if store.storedLibraryUnreadable { unreadableRow.padding(.horizontal, sizeClass == .compact ? 16 : 24) }
                    if let syncNote { syncNoteRow(syncNote).padding(.horizontal, sizeClass == .compact ? 16 : 24) }
                    emptyShelf
                } else {
                    let margin: CGFloat = sizeClass == .compact ? 16 : 24
                    VStack(alignment: .leading, spacing: 18) {
                        if store.storedLibraryUnreadable { unreadableRow }
                        if let syncNote { syncNoteRow(syncNote) }
                        // The chips wrap inside the shelf's margins: none is cut at the edge of the screen.
                        if controls == .bottom { FilterChips() }
                        orderLine
                        // With no title matching, the finds in the text follow the order line with no empty grid
                        // (and its spacing) between them.
                        if !(visible.isEmpty && textSearch.isShowing) { books }
                        if textSearch.isShowing {
                            ShelfTextResults(search: textSearch, open: { book, place in open(book, at: place, jump: true, query: textSearch.words) },
                                             coverFrame: { id, frame in frames.rects[id] = frame })
                        }
                    }
                    .padding(.horizontal, margin)
                    // Breathing room under the bar (or the large title) before the chips.
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
            }
            .onScrollPhaseChange { _, phase in scrolling = phase != .idle }
            #if os(tvOS)
            // The remote starts on the first book, not on the bar above the shelf: the focus engine puts it there
            // as the shelf comes up.
            .defaultFocus($focusedBook, visible.first?.id)
            // A library that arrives after the shelf (the first books from the other devices): the first of them
            // takes the remote once its cover is there.
            .onChange(of: store.books.isEmpty) { _, empty in
                guard !empty, focusedBook == nil else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    if focusedBook == nil { focusedBook = visible.first?.id }
                }
            }
            #endif
            #if os(iOS) || os(visionOS)
            // Pull to refresh is the Sync button too (the system's own pull, no gesture of ours on the books).
            .refreshable { if offersSyncButton { await sync?.runButton() } }
            #endif
            // A pointer moving over the shelf (a Mac, an iPad with a trackpad) is someone about to click.
            .onContinuousHover { _ in
                if orderHold.isHolding, let since = orderHold.stillSince, Date.now.timeIntervalSince(since) > 0.25 {
                    orderHold.touched(at: .now)
                }
            }
            .livingShelf(frames: frames, books: settings.shelfLayout == .grid ? visible : [])
            #if !os(visionOS)
            // On visionOS the window's own glass is the shelf's background.
            .background(Palette.paper)
            #endif
            .navigationTitle("Library")
            // What the last press of the Sync button found, kept true as later passes go by.
            #if !os(visionOS) && !os(tvOS)
            .navigationSubtitle(offersSyncButton ? SyncStatusPanel.resultText(sync?.lastResult) ?? Text(verbatim: "") : Text(verbatim: ""))
            #endif
            .task {
                // A UI test run opens its book as soon as the library has it, without the opening film.
                if UITestMode.opensBook {
                    // Once a launch: the shelf comes back when "‹" closes the book, this task runs again with it,
                    // and the book must not open over the shelf once more.
                    guard !UITestMode.bookOpened else { return }
                    for _ in 0..<100 where store.books.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                    // "-uiTestOpen <title>" picks the book, for store screenshots of the demo shelf.
                    let wanted = CommandLine.value(after: "-uiTestOpen")
                    if let book = store.books.first(where: { wanted == nil || $0.title == wanted }), opened == nil {
                        UITestMode.bookOpened = true
                        reading = ReaderModel(bookID: book.id, store: store)
                        opened = book.id
                    }
                    return
                }
                #if DEBUG
                // "-uiTestOpenFirstBookAfter <seconds>" opens the first book on the shelf with its opening film after
                // that pause, to film the opening; "-uiTestCloseBookAfter <seconds>" then closes it with its closing
                // film after a further pause.
                if let delay = Double(CommandLine.value(after: "-uiTestOpenFirstBookAfter") ?? "") {
                    Task {
                        try? await Task.sleep(for: .seconds(delay))
                        if let book = visible.first, opened == nil { open(book) }
                        guard let after = Double(CommandLine.value(after: "-uiTestCloseBookAfter") ?? "") else { return }
                        try? await Task.sleep(for: .seconds(after))
                        if opened != nil, flight == nil { close() }
                    }
                }
                #endif
                let asked = DemoLibrary.shelfImports()
                if !asked.isEmpty { await runImport(asked) }
                #if DEBUG
                // "-uiTestShelfSearch <words>" types the words into the shelf's search, and "-uiTestOpenTextHitAfter
                // <seconds>" then opens the first find in the text, to look at the search without driving the UI.
                if UITestMode.isOn, let words = CommandLine.value(after: "-uiTestShelfSearch") {
                    settings.query.search = words
                    if let delay = Double(CommandLine.value(after: "-uiTestOpenTextHitAfter") ?? "") {
                        try? await Task.sleep(for: .seconds(delay))
                        if let found = textSearch.results.first, let hit = found.finds.hits.first,
                           let book = store.books.first(where: { $0.id == found.book }) {
                            open(book, at: ReadingPosition(chapter: hit.chapter, block: hit.block, fractionInChapter: 0, offset: hit.offset),
                                 jump: true)
                        }
                    }
                }
                // "-askSameBook" shows the same-book question with a made-up file, to look at the card.
                if ProcessInfo.processInfo.arguments.contains("-askSameBook") {
                    questions.add(SameBookQuestion(files: [.init(fileName: "lantern-road-2141-2190.epub", file: UUID(), book: UUID(),
                                                            matchedBook: UUID(), matchedTitle: "The Lantern Road", reason: .pattern)],
                                              decides: true))
                }
                // "-openEditor" opens the editor on the first book made of several files, or else on joining the
                // most books that share a title (or the first two), to look at it. Nothing is changed unless Save is pressed.
                #if os(macOS)
                if ProcessInfo.processInfo.arguments.contains("-openEditor") {
                    // A demo library may still be being put on the shelf.
                    for _ in 0..<15 where !store.books.contains(where: { $0.files.count > 1 }) {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                    if let book = store.books.first(where: { $0.files.count > 1 }) {
                        openWindow(id: BookEditorRequest.windowID, value: BookEditorRequest(books: [book.id]))
                    } else {
                        // The most books with one title, as when files of one book came in on their own.
                        let same = Dictionary(grouping: store.books) { BookMatcher.key(title: $0.title, author: "") }
                            .values.max { $0.count < $1.count } ?? []
                        let chosen = same.count > 1 ? same : Array(store.books.prefix(2))
                        if chosen.count > 1 { openWindow(id: BookEditorRequest.windowID, value: BookEditorRequest.joining(chosen)) }
                    }
                }
                #endif
                #endif
            }
            // Apple TV's search would stand a keyboard over the shelf; its few books are found by their covers.
            #if !os(tvOS)
            .searchable(text: $settings.query.search, prompt: "Title, author or series")
            #endif
            // The same words are looked for in the text of the books the filters show.
            .onChange(of: settings.query.search, initial: true) { runTextSearch() }
            .onChange(of: settings.query.sort) { runTextSearch() }
            // Searched again when the books the filters show change: a filter, a book added, removed or given another
            // status (a search typed while books are still coming in finds them too).
            .onChange(of: textSearchBooks) { runTextSearch() }
            #if os(iOS) || os(visionOS)
            .searchToolbarBehavior(searchInBar && fit >= .searchIcon ? .minimize : .automatic)
            #endif
    }

    /// The shelf with its bar: ranked where the system can rank toolbar items (iOS 27, macOS 27), as before
    /// elsewhere.
    @ViewBuilder
    private func barred(_ content: some View) -> some View {
        #if os(visionOS)
        content.toolbar { toolbar }
        #elseif os(tvOS)
        content.toolbar { tvToolbar }
        #else
        if #available(iOS 27.0, macOS 27.0, *) {
            content.toolbar { rankedToolbar }
        } else {
            content.toolbar { toolbar }
        }
        #endif
    }

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            barred(shelf)
            // Books that arrived through a watched folder are told about like any import.
            // One window takes each report, and one that came while no shelf was open is told when one opens.
            .onChange(of: watched.reportID) {
                if let report = watched.takeReport() { tell(report, grouping: settings.grouping) }
            }
            .onAppear {
                if let report = watched.takeReport() { tell(report, grouping: settings.grouping) }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    selectionBar
                        // The bar is there the moment Select mode starts, as fast as before; going, only its glass
                        // dissolves.
                        .transition(.identity)
                } else if let sync, opened == nil {
                    // Another device asks this one for books it holds: above the search field, like the bar of Select.
                    AskedBanner(sync: sync)
                }
            }
            // Select mode starting (a long press, a right click) is felt, as a long-press menu was.
            .sensoryFeedback(.selection, trigger: selecting) { old, new in !old && new }
            // What the new Sync settings changed here, told once.
            .modifier(SyncSettingsNote())
            // Another device keeping book files in the same storage chose another rule: asked once.
            .modifier(RuleQuestionAlert())
            .onChange(of: currentSyncNote, initial: true) { _, now in
                if let now { withAnimation(reduceMotion ? nil : .default) { syncNote = now } }
            }
            .overlay(alignment: .bottom) { noticeView }
            // A Remove made here, from the shelf or a book's card: the line with "Undo", which puts the books back
            // from Recently Deleted at once.
            .onChange(of: store.lastRemoval?.id, initial: true) {
                guard let removal = store.takeRemoval() else { return }
                tellRemoved(removal)
            }
            .overlay(alignment: .top) {
                if let progress = store.importProgress {
                    ImportProgressBar(progress: progress)
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.35), value: store.importProgress == nil)
            // A book opened from Files or Finder comes to a shelf already open, not to a new window.
            #if !os(tvOS)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            #endif
            .onOpenURL { openExternal($0) }
            .sheet(isPresented: Binding(get: { archiveImport.findings != nil }, set: { if !$0, archiveImport.findings != nil { archiveImport.cancel() } })) {
                if let findings = archiveImport.findings {
                    FolderImportSheet(model: archiveImport, findings: findings) {
                        Task {
                            await archiveImport.run(store: store, stats: stats, sync: sync)
                            if let line = archiveImport.result { show(line) }
                        }
                    }
                }
            }
            .navigationDestination(item: $opened) { id in
                ReaderView(bookID: id, prepared: reading?.bookID == id ? reading : nil, close: close)
                    #if os(tvOS)
                    .environment(\.overReader, overReader)
                    #endif
            }
            // A book the watch asked to hear; the one open, if another, is put away first, and a book in flight
            // lands before it opens. The watch controls the book on screen.
            .onChange(of: WatchBridge.shared.openRequest) { _, id in
                guard let id, let book = store.book(id) else { return }
                WatchBridge.shared.openHandled()
                guard opened != id else { return }
                let wasOpen = opened != nil
                opened = nil
                Task {
                    try? await Task.sleep(for: .milliseconds(wasOpen ? 600 : 0))
                    for _ in 0..<40 where flight != nil { try? await Task.sleep(for: .milliseconds(100)) }
                    open(book)
                }
            }
            .onChange(of: openedKeeper) { _, keeperID in goOn(in: keeperID) }
            .onChange(of: opened, initial: true) { _, id in WatchBridge.shared.presented = id }
            // Apple TV has no Files to import from: its books come from the other devices through sync.
            #if !os(tvOS)
            .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                          allowedContentTypes: importing == .folder ? [.folder] : Self.bookTypes,
                          allowsMultipleSelection: true) { result in
                // Folders are told by the picked items: `importing` may already be cleared when the dialog closes.
                if case .success(let urls) = result { Task { await runImport(urls) } }
            }
            #endif
            // VoiceOver's Remove on a book asks here; in Select mode the question comes out of the bar's actions.
            .modifier(RemoveBooksQuestion(count: removing.count, isPresented: Binding(get: { confirmRemove && !selecting },
                                                                                      set: { confirmRemove = $0 })) {
                removeChecked = removing
            })
            .modifier(RemoveCheck(confirmed: $removeChecked) { gone, offersUndo in
                store.remove(gone, offersUndo: offersUndo)
                removing = []
                if gone == selection { endSelection() } else { selection.subtract(gone) }
            })
            .sheet(isPresented: $showRecentlyDeleted) {
                NavigationStack {
                    RecentlyDeletedView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showRecentlyDeleted = false } }
                        }
                }
                .tint(settings.accent.tint)
                .hiddenUnderLock().sheetWidth()
            }
            #if os(iOS) || os(visionOS)
            .sheet(isPresented: $showSettings) {
                SettingsView(initialSection: settingsAt)
                    .tint(settings.accent.tint)
                    .preferredColorScheme(settings.appLook.colorScheme)
                    .hiddenUnderLock().sheetWidth()
            }
            #elseif os(tvOS)
            // Apple TV's sheets are small cards: Settings takes the whole screen, and Back closes it.
            .fullScreenCover(isPresented: $showSettings) {
                SettingsView(initialSection: settingsAt)
                    .background(Palette.paper.ignoresSafeArea())
                    .tint(settings.accent.tint)
                    .preferredColorScheme(settings.appLook.colorScheme)
            }
            .sheet(item: $tvChoices) { tvChoicesCard($0) }
            // What the shelf and the reader show keeps the accent; only the bar above them takes the white below.
            .tint(settings.accent.tint)
            #endif
        }
        #if os(tvOS)
        // Apple TV's bar draws its symbols in the tint of the navigation stack: white on the glass, as the system's
        // own bars, not the accent, which is hard to make out on the dark glass from across the room.
        .tint(Color.primary)
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { shelfSize = $0 }
        // The order held since a book was opened goes once the shelf has been on screen and still for a while; the
        // books then move to their places where they can be seen, never under a finger about to tap.
        .onChange(of: shelfStill, initial: true) { _, still in orderHold.update(still: still, at: .now) }
        .task(id: orderHold.releaseAt) {
            guard let at = orderHold.releaseAt else { return }
            try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            orderHold.releaseIfSettled(at: .now)
        }
        // A sort the reader picks is shown at once.
        .onChange(of: settings.query.sort) { orderHold.release() }
        #if os(iOS)
        // How a foldable is held decides where the chips and the bar go; the reader listens the same way.
        .background { HingeWatcher().allowsHitTesting(false).accessibilityHidden(true) }
        #endif
        // While the same-book question is up, nothing else in the window answers: not the bar, not the search,
        // not the shelf. A second import could otherwise start under the card.
        .disabled(questions.current != nil)
        .accessibilityHidden(questions.current != nil)
        // The one place the scheme is set, for the shelf and the book pushed over it: an outer scheme would win
        // over one the reader set inside, and on the Mac a scheme the reader asked for stays on the window after
        // it is gone. So the reader's theme is chosen here while a book is open, the app's look otherwise.
        .preferredColorScheme(opened == nil ? settings.appLook.colorScheme : settings.readerTheme.colorScheme ?? settings.appLook.colorScheme)
        // Books imported from here or from a watched folder start with the status chosen in Settings.
        .onChange(of: settings.newBookStatus, initial: true) { _, status in store.newBookStatus = status }
        // A book removed now is kept in Recently Deleted for the time chosen in Settings.
        .onChange(of: settings.trashRetention, initial: true) { _, retention in store.trashRetention = retention }
        .background {
            // The window size and the bar height, for drawing the page the reader will show.
            GeometryReader { proxy in
                Color.clear.ignoresSafeArea().onChange(of: proxy.size, initial: true) { _, _ in
                    frames.window = CGSize(width: proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing,
                                           height: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
                    frames.topInset = proxy.safeAreaInsets.top + Self.barHeight
                    frames.bottomInset = proxy.safeAreaInsets.bottom
                }
            }
            #if os(iOS)
            // The fold of an open foldable across the whole window, measured as the reader measures it.
            HingeWatcher { frames.fold = $0 }.ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
            #endif
        }
        .sheet(isPresented: Binding(get: { sync?.showsCoverSigns == true }, set: { sync?.showsCoverSigns = $0 })) {
            if let sync {
                CoverSignsLegend(storage: sync.isOn ? sync.filesStorage ?? sync.libraryStorage : nil,
                                 filesOnDevices: settings.filesPlace == .devices, keepsAll: settings.keepFiles == .all)
                    .environment(settings)
                    .hiddenUnderLock()
            }
        }
        .sheet(item: $card) { book in
            BookCard(bookID: book.id)
                .environment(store)
                .environment(settings)
                .hiddenUnderLock().sheetWidth()
        }
        // The question about the same book sits on a plain card of its own: an alert's glass takes on the
        // colours of the covers behind it, and its words and buttons get hard to read. It covers the navigation
        // bar too, so nothing above it can be reached while it waits for an answer.
        .overlay {
            if let question = questions.current {
                SameBookCard(question: question, decides: question.decides && settings.grouping == nil) { together in
                    Task { await answer(question, together: together) }
                }
                .transition(cardMotion)
            }
        }
        .animation(cardSpring, value: questions.current?.id)
        // A file from another app: add it to the library, or just open it.
        .overlay {
            if let question = opener.question, questions.current == nil {
                ExternalOpenCard(question: question) { choice, remember in
                    routeExternal(opener.answer(choice, remember: remember), files: question.files.map(\.url))
                } cancel: {
                    opener.question = nil
                    ExternalOpener.removeInboxCopies(question.files.map(\.url))
                }
                .transition(cardMotion)
            }
        }
        .animation(cardSpring, value: opener.question?.id)
        // Another iCloud account: sync waits for the answer, and nothing is merged without it.
        .overlay {
            if let sync, sync.accountChange != nil {
                AccountChangeCard { choice in sync.answerAccountChange(choice) }
                    .transition(cardMotion)
            }
        }
        .animation(reduceMotion ? nil : cardSpring, value: sync?.accountChange?.id)
        // A file of a book in Recently Deleted: put the book back, or only read the file. The received file is kept
        // either way.
        .confirmationDialog("Restore from Recently Deleted?",
                            isPresented: Binding(get: { opener.restore != nil }, set: { if !$0 { opener.restore = nil } }),
                            titleVisibility: .visible, presenting: opener.restore) { question in
            Button("Restore") { restoreFromExternal(question) }
            Button("Just Open") { routeExternal(ExternalOpenRouter.justOpen(question.files), files: question.files.map(\.url)) }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            if question.books.count == 1, let title = store.recentlyDeleted.first(where: { $0.id == question.books[0] })?.book.title {
                Text("You removed “\(title)”. Restoring brings it back with its place, bookmarks and notes.")
            } else {
                Text("Some of these files belong to books you removed. Restoring brings them back with their places, bookmarks and notes.")
            }
        }
        #if os(iOS) || os(visionOS)
        // "Just Open": the reader over the shelf, which is where closing it comes back to.
        .fullScreenCover(item: $opener.viewer, onDismiss: { if ViewerHub.shared.added != nil { takeAddedFromViewer() } }) { session in
            ViewerReader(session: session, library: store) { opener.viewer = nil }
                .onDisappear { session.end() }
                .hiddenUnderLock()
        }
        #endif
        // A book added from a viewer: told about here, and opened at the place it was read to.
        .onChange(of: ViewerHub.shared.added?.id) { _, added in
            #if os(iOS) || os(visionOS)
            // The cover goes first; the book opens once it is away.
            if added != nil, opener.viewer != nil { return }
            #endif
            if added != nil { takeAddedFromViewer() }
        }
        .onAppear { if ViewerHub.shared.added != nil { takeAddedFromViewer() } }
        // After switching devices, when the other devices read further, later or aloud: one choice, a row per place,
        // and "Stay here", over the shelf or the open book alike. Nothing moves by itself.
        .overlay(alignment: .bottom) {
            if let sync, let choice = sync.offeredChoice, questions.current == nil {
                ContinueChoiceCard(choice: choice, store: store, needsFiles: sync.needsFiles) { option in
                    sync.take(option)
                } stay: {
                    sync.stayHere()
                } forget: { option in
                    sync.forget(option)
                } forgetOthers: {
                    sync.keepOnlyThisPlace()
                }
                .padding(.bottom, 24)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: sync?.offeredChoice)
        .onChange(of: settings.continueRule, initial: true) { _, rule in sync?.continueRuleChanged(rule) }
        .onChange(of: settings.deviceName) { _, name in sync?.renameDevice(name) }
        // Handoff from another device: the book opens at the place the forward rule picks.
        .onContinueUserActivity(SyncCenter.readingActivityType) { activity in sync?.continueReading(activity) }
        .onChange(of: sync?.continuation) { _, continuation in
            guard let continuation, let book = store.book(continuation.book) else { return }
            sync?.continuation = nil
            card = nil
            // The book is open here already: the reader moves, without closing and opening again, and the
            // paragraph it lands on lifts so the eye finds it.
            if opened == book.id, let reading, reading.bookID == book.id {
                if let position = continuation.position {
                    let listen = continuation.listen || (reading.narrator.speaking && !reading.narrator.paused)
                    reading.prepareContinuation(at: position)
                    Task {
                        await reading.show(position.resolvedChapter(in: reading.chapters), at: .saved(position), jump: true)
                        guard opened == book.id, self.reading === reading else { return }
                        reading.liftParagraph(at: position)
                        // "Listen here": the voice goes on from the place the other device's voice was at.
                        if listen { reading.startListening(at: position, settings: settings) }
                    }
                }
                return
            }
            continueReading(book, at: continuation.position, listen: continuation.listen)
        }
        // A Handoff waits for its book to come from the other device.
        .overlay(alignment: .bottom) {
            if let sync, let title = sync.waitingForHandoff, opened == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(title.isEmpty ? String(localized: "Getting the book from your other device…")
                                       : String(localized: "Getting “\(title)” from your other device…"))
                        .font(.subheadline).lineLimit(2)
                    Button("Cancel") { sync.cancelWaitingHandoff() }.buttonStyle(.bordered).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .glassEffect(.regular.interactive(), in: Capsule())
                .glassEffectTransition(.materialize)
                .padding(.horizontal, 16).padding(.bottom, 24)
            }
        }
        .animation(.easeOut(duration: 0.25), value: sync?.waitingForHandoff)
        .animation(.easeOut(duration: 0.25), value: sync?.askedOfMe)
        // The files asked for from another device came: the book opens.
        .onChange(of: sync?.arrived) { _, id in
            guard let id, let book = store.book(id) else { return }
            sync?.arrived = nil
            card = nil
            continueReading(book, at: nil)
        }
        // Above the navigation bars too: the open page covers the whole window.
        .overlay {
            if let flight {
                BookFlightView(book: flight.book, from: flight.from, progress: flight.progress,
                               paper: settings.readerTheme.paper, ink: settings.readerTheme.ink, page: flight.page,
                               spread: flight.spread)
                    .opacity(flight.opacity)
            }
        }
    }

    /// The shelf is on screen and nothing moves or touches it: no book open or in flight, no finger on a book, no
    /// scroll, nothing over it, the app in front.
    private var shelfStill: Bool {
        var covered = card != nil || questions.current != nil || opener.question != nil || confirmRemove
        #if os(iOS) || os(visionOS)
        covered = covered || showSettings || opener.viewer != nil
        #endif
        return opened == nil && flight == nil && !scrolling && scenePhase == .active && !covered
    }

    #if os(tvOS)
    /// Something the shelf shows can stand over an open book: the same-book question, the question about a file
    /// from another app, Restore from Recently Deleted, the question about another iCloud account, or the choice of
    /// where to continue. The one value the reader needs (`ReaderView.textBare`): while it holds, the page under it
    /// lets the remote go to what is over it. (The question about the rule for book files is asked on the shelf
    /// only, `RuleQuestionAlert`: over a book nothing shows, so the page keeps the remote.)
    private var overReader: Bool {
        questions.current != nil || opener.question != nil || opener.restore != nil
            || sync?.accountChange != nil || sync?.choice != nil
    }
    #endif

    /// The reader's text starts right under the status bar; its controls float over it and take no room.
    static var barHeight: CGFloat { 0 }

    /// Every kind of file the import picker offers: the books the app reads and the archives books come in.
    static let bookTypes: [UTType] = {
        var types: [UTType] = [.epub, .plainText, .rtf, .html, .zip, .pdf]
        let declared = ["org.gribuser.fb2", "org.gribuser.fb2-zip", "com.amazon.mobipocket-ebook", "com.amazon.azw3",
                        "com.microsoft.html-help", "com.umd.umd-ebook", "org.ietf.mhtml", "net.daringfireball.markdown",
                        "org.oasis-open.opendocument.text-flat-xml", "com.rarlab.rar-archive", "org.7-zip.7-zip-archive",
                        "com.lizardtech.djvu", "cx.c3.cbz-archive", "cx.c3.cbr-archive", "cx.c3.cb7-archive"]
        types += declared.map { UTType(importedAs: $0) }
        // The system's own types for the same files, and for extensions no declaration names (".pdb").
        let extensions = (BookFormat.fileExtensions + ArchiveKind.fileExtensions).filter { !$0.contains(".") }
        types += extensions.compactMap { UTType(filenameExtension: $0) }
        var seen: Set<String> = []
        return types.filter { seen.insert($0.identifier).inserted }
    }()

    // MARK: Content

    private var emptyShelf: some View {
        ContentUnavailableView {
            Label("Your shelf is empty", systemImage: "books.vertical")
        } description: {
            Text("Add EPUB, FB2, MOBI, AZW3, TXT, DOCX, PDF, DjVu, comics and other books, or an archive of them. Files of one book are kept together.")
        } actions: {
            #if os(tvOS)
            Text("Books you add on your iPhone, iPad or Mac come here when the library syncs with iCloud.")
            #else
            Button("Import books") { importing = .files }.primaryActionStyle()
            Button("Import a folder") { importing = .folder }
            #endif
        }
        .padding(.top, 80)
    }

    /// The books, or the word that none match. They move to their places when the view, the cover size, the sort,
    /// the filters or the search change (`shelfMotion`); with Reduce Motion the whole shelf fades over instead.
    private var books: some View {
        ZStack(alignment: .top) {
            Group {
                if visible.isEmpty {
                    ContentUnavailableView("No books match", systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("Change the filters or the search to see more books."))
                        .padding(.top, 60)
                } else if settings.shelfLayout == .grid {
                    grid
                } else {
                    list
                }
            }
            .id(fadeKey)
            .transition(.opacity)
        }
        .animation(shelfMotion, value: settings.shelfLayout)
        .animation(shelfMotion, value: visibleIDs)
        // The slider follows the finger; with Reduce Motion the covers take the new size at once.
        .animation(reduceMotion ? nil : shelfMotion, value: settings.coverWidth)
    }

    /// How books travel to their new places on the shelf; with Reduce Motion a plain fade.
    private var shelfMotion: Animation {
        reduceMotion ? .easeInOut(duration: 0.25) : .spring(duration: 0.45, bounce: 0.12)
    }

    /// With Reduce Motion books do not travel: a new view, order or set of books is a new shelf that fades in over
    /// the old one. Without it the shelf stays one view and its books move.
    private var fadeKey: Int {
        guard reduceMotion else { return 0 }
        var hasher = Hasher()
        hasher.combine(settings.shelfLayout)
        hasher.combine(visibleIDs)
        return hasher.finalize()
    }

    /// The covers of the grid and the list are one: switching the view moves each to its place (not with Reduce
    /// Motion, where the shelf fades over).
    private var coverSpace: Namespace.ID? { reduceMotion ? nil : covers }

    private var grid: some View {
        // Phone width fits three covers at the medium size, two at the large one.
        #if os(tvOS)
        // Seen from across the room: the covers share the shelf's width, as many to a row as the chosen size gives
        // (`TVShelf`), with room between them for the focused cover to lift.
        let gap = TVShelf.gap(shelf: shelfWidth)
        // A lifted cover grows past its cell by about this much on every side: the rows and the line above keep clear.
        let lift = gap * 2 / 3
        let columns = Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top),
                            count: TVShelf.columns(coverWidth: settings.coverWidth))
        #else
        let width = sizeClass == .compact ? settings.coverWidth * 0.74 : settings.coverWidth
        let gap: CGFloat = sizeClass == .compact ? 16 : 22
        let lift: CGFloat = 0
        let columns = [GridItem(.adaptive(minimum: width, maximum: width * 1.35), spacing: gap, alignment: .top)]
        #endif
        return LazyVGrid(columns: columns, spacing: 24 + lift) {
            if bySeries {
                ForEach(runs) { run in
                    Section {
                        ForEach(run.books, content: gridCell)
                    } header: {
                        SeriesHeading(run: run).padding(.top, run.id == 0 ? 0 : 10)
                    }
                }
            } else {
                ForEach(visible, content: gridCell)
            }
        }
        .padding(.top, lift)
        #if os(tvOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        #endif
    }

    private func gridCell(_ book: Book) -> some View {
        Button { tap(book) } label: {
            GridCell(book: book, selected: selection.contains(book.id), selecting: selecting,
                     coverHidden: !reduceMotion && flight?.book.id == book.id, lookAlike: lookAlikes.contains(book.id), coverSpace: coverSpace)
        }
        .buttonStyle(.pressableTile)
        #if os(tvOS)
        .focused($focusedBook, equals: book.id)
        #endif
        .modifier(BookPress(hold: { pressAndHold(book) }, rightClick: { choose(book) }) {
                        bookAccessibilityActions(book)
                    } menu: { bookMenu(book) })
        // The cover is the top of the cell: as wide as the cell, half again as tall.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            frames.rects[book.id] = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width * 1.5)
        }
        // In Low Data Mode only the covers on screen come down.
        .onScrollVisibilityChange(threshold: 0.01) { shown in sync?.coverOnScreen(book.id, shown) }
    }

    @ViewBuilder
    private var list: some View {
        if bySeries {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(runs) { run in
                    SeriesHeading(run: run).padding(.top, run.id == 0 ? 0 : 12)
                    rows(run.books)
                }
            }
        } else {
            rows(visible)
        }
    }

    private func rows(_ books: [Book]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(books) { book in
                Button { listClick(book) } label: {
                    ListRow(book: book, selected: selection.contains(book.id), selecting: selecting, lookAlike: lookAlikes.contains(book.id),
                            coverSpace: coverSpace)
                }
                    .buttonStyle(.pressable)
                    .modifier(BookPress(hold: { pressAndHold(book) }, rightClick: { choose(book) }) {
                        bookAccessibilityActions(book)
                    } menu: { bookMenu(book) })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        frames.rects[book.id] = CGRect(x: frame.minX + 14, y: frame.midY - 25.5, width: 34, height: 51)
                    }
                    .onScrollVisibilityChange(threshold: 0.01) { shown in sync?.coverOnScreen(book.id, shown) }
                // Between rows only: under the last one it would stick out past the rounded corners.
                if book.id != books.last?.id { Divider().padding(.leading, 62) }
            }
        }
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: Book actions
    //
    // A book has no menu of its own: a long press or a right click chooses it in Select mode, and every action on
    // books is in the Select bar. VoiceOver offers the same actions on each book. Both go through the functions
    // below, the one place books are acted on from the shelf.

    /// What can be done to books from the shelf.
    private enum BookAction: Hashable {
        case status, join, details, upload, arrange, split, remove

        /// Which stay on the bar first when it is short of room; the rest go into its "More" menu.
        static let priority: [BookAction] = [.status, .remove, .details, .join, .upload, .split, .arrange]
    }

    /// The actions for these books, in the order the bar shows them.
    private func bookActions(for ids: Set<Book.ID>) -> [BookAction] {
        let single = ids.count == 1 ? ids.first.flatMap(store.book) : nil
        var actions: [BookAction] = [.status]
        if ids.count > 1 { actions.append(.join) }
        // Also while nothing is chosen yet (the bar is disabled then), so the bar keeps its layout when the first book is
        // chosen: else Keep, which fitted, goes into More and Remove moves under the finger that was going to press it.
        if single != nil || ids.isEmpty { actions.append(.details) }
        if sync?.offersKeeping == true { actions.append(.upload) }
        if let single, single.files.count > 1 {
            #if os(macOS)
            actions.append(.arrange)
            #endif
            actions.append(.split)
        }
        actions.append(.remove)
        return actions
    }

    /// The control for one action on these books, for the bar and its "More" menu.
    @ViewBuilder
    private func bookControl(_ action: BookAction, for ids: Set<Book.ID>) -> some View {
        switch action {
        case .status:
            // A status all the chosen books share is ticked.
            let shared = Set(ids.compactMap { store.book($0)?.status })
            Menu {
                ForEach(ReadingStatus.allCases) { status in
                    Toggle(isOn: Binding(get: { shared == [status] }, set: { _ in setStatus(status, of: ids) })) {
                        Label { Text(status.label) } icon: { StatusDot(color: status.color(accent: settings.accent.color)) }
                    }
                }
                // The bar's own label style would reach the menu's rows, and the Mac's menu would drop their dots.
                .labelStyle(.titleAndIcon)
            } label: { Label("Status", systemImage: "bookmark") }
        case .join:
            // Books of text, of pages and of pictures are read differently and are not joined.
            Button("Join", systemImage: "square.stack") { join(ids) }
                .disabled(!store.canJoin(ids))
        case .details:
            Button("Details", systemImage: "info.circle") { showDetails(ids) }
        case .upload:
            // Kept in storage for every device: Stop Keeping when every chosen book is kept.
            if allKept(ids) {
                Button("Stop Keeping", systemImage: "pin.slash") { stopKeeping(ids) }
                    .controlCaption(String(localized: "Stop Keeping"))
                    .accessibilityIdentifier("shelf.stopKeeping")
            } else {
                Button("Keep in Storage", systemImage: "pin") { upload(ids) }
                    .controlCaption(String(localized: "Keep"))
                    .accessibilityIdentifier("shelf.keepInStorage")
            }
        case .arrange:
            Button("Arrange Files…", systemImage: "list.number") { arrange(ids) }
                .controlCaption(String(localized: "Arrange"))
        case .split:
            Button("Split into \(ids.first.flatMap(store.book)?.files.count ?? 2) books", systemImage: "square.split.2x1") { split(ids) }
                .controlCaption(String(localized: "Split"))
        case .remove:
            Button("Remove", systemImage: "trash", role: .destructive) { askToRemove(ids) }
                // The row draws its symbols in the tint: red here, as a destructive action reads everywhere.
                .tint(.red)
        }
    }

    /// Whether every one of these books is kept in storage for every device.
    private func allKept(_ ids: Set<Book.ID>) -> Bool {
        guard let sync, !ids.isEmpty else { return false }
        return ids.allSatisfy(sync.isKept)
    }

    /// The same actions on one book, for VoiceOver.
    @ViewBuilder
    private func bookAccessibilityActions(_ book: Book) -> some View {
        let ids: Set<Book.ID> = [book.id]
        ForEach(ReadingStatus.allCases) { status in
            Button("Status: \(status.label)") { setStatus(status, of: ids) }
        }
        Button("Details") { showDetails(ids) }
        if sync?.offersKeeping == true {
            if allKept(ids) { Button("Stop Keeping") { stopKeeping(ids) } } else { Button("Keep in Storage") { upload(ids) } }
        }
        if book.files.count > 1 {
            #if os(macOS)
            Button("Arrange Files…") { arrange(ids) }
            #endif
            Button("Split into \(book.files.count) books") { split(ids) }
        }
        Button("Select") { choose(book) }
        Button("Remove") { askToRemove(ids) }
    }

    /// Apple TV's menu of a book (a long press of select): the actions the Select bar has for it, then Select.
    @ViewBuilder
    private func bookMenu(_ book: Book) -> some View {
        #if os(tvOS)
        let ids: Set<Book.ID> = [book.id]
        ForEach(bookActions(for: ids), id: \.self) { bookControl($0, for: ids) }
            .labelStyle(.titleAndIcon)
        Button("Select", systemImage: "checkmark.circle") { choose(book) }
        #endif
    }

    /// Select mode ends once an action was taken on the chosen books; an action on another book leaves it.
    private func done(with ids: Set<Book.ID>) {
        if selecting, ids == selection { endSelection() }
    }

    private func setStatus(_ status: ReadingStatus, of ids: Set<Book.ID>) {
        guard !ids.isEmpty else { return }
        store.setStatus(status, for: ids)
        done(with: ids)
    }

    private func join(_ ids: Set<Book.ID>) {
        #if os(macOS)
        // On the Mac the order is set in the editor before anything is joined.
        openWindow(id: BookEditorRequest.windowID, value: BookEditorRequest.joining(store.books.filter { ids.contains($0.id) }))
        #else
        store.merge(ids)
        #endif
        done(with: ids)
    }

    private func showDetails(_ ids: Set<Book.ID>) {
        guard ids.count == 1, let book = ids.first.flatMap(store.book) else { return }
        done(with: ids)
        card = book
    }

    /// The chosen books are kept in storage for every device whatever their status ("Keep in Storage"), so every
    /// device can open them.
    private func upload(_ ids: Set<Book.ID>) {
        guard !ids.isEmpty, let sync else { return }
        sync.keepInLibrary(ids)
        done(with: ids)
        // A short line like a Remove's, so the action is seen to have been taken.
        let title = ids.count == 1 ? ids.first.flatMap(store.book)?.title : nil
        show(title.map { String(localized: "Kept in storage: “\($0)”") } ?? String(localized: "Books kept in storage: \(ids.count)"))
    }

    /// The rule decides again about these books ("Stop Keeping").
    private func stopKeeping(_ ids: Set<Book.ID>) {
        guard !ids.isEmpty, let sync else { return }
        sync.stopKeeping(ids)
        done(with: ids)
    }

    private func arrange(_ ids: Set<Book.ID>) {
        #if os(macOS)
        guard ids.count == 1 else { return }
        openWindow(id: BookEditorRequest.windowID, value: BookEditorRequest(books: Array(ids)))
        done(with: ids)
        #endif
    }

    private func split(_ ids: Set<Book.ID>) {
        guard ids.count == 1, let id = ids.first else { return }
        done(with: ids)
        store.split(id)
    }

    private func askToRemove(_ ids: Set<Book.ID>) {
        guard !ids.isEmpty else { return }
        removing = ids
        confirmRemove = true
    }

    /// A long press: the book is chosen, and the tap its release brings is let go.
    private func pressAndHold(_ book: Book) {
        heldBook = book.id
        heldAt = .now
        choose(book)
    }

    /// How long after a long press its release tap may still come. A later tap on the book is deliberate and is
    /// never swallowed. No gesture follows the touch to its end, since one that does keeps a drag that starts on a
    /// book from scrolling the shelf.
    private static let releaseWindow: TimeInterval = 3

    /// A long press or a right click chooses the book in Select mode. A book already chosen keeps the choice as it
    /// is; in Select mode another book joins the chosen ones.
    private func choose(_ book: Book) {
        if selecting {
            selection.insert(book.id)
        } else {
            // Select mode starts in the same frame as the press is felt, unanimated: a spring here held the bar
            // back by a frame, and its glass came up whole on the first frame anyway.
            selection = [book.id]
            selecting = true
        }
    }

    /// How a question card comes and goes: it grows a little into place with a soft spring, as a system alert does,
    /// and only fades under Reduce Motion. It comes to rest exactly where it stood.
    private var cardMotion: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity)
    }

    private var cardSpring: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.2)
    }

    /// How Select mode goes: the bar's glass dissolves with a spring, calmer under Reduce Motion. It comes at once.
    private var selectMotion: Animation { reduceMotion ? .smooth : .bouncy }

    private func tap(_ book: Book) {
        #if os(macOS)
        // A Control-click is the Mac's secondary click: it chooses the book, as a right click does.
        if NSEvent.modifierFlags.contains(.control) {
            heldBook = nil
            choose(book)
            return
        }
        #endif
        // The release of the long press that just chose this book.
        if let held = heldBook {
            heldBook = nil
            if held == book.id, Date.now.timeIntervalSince(heldAt) < Self.releaseWindow { return }
        }
        if selecting {
            if selection.contains(book.id) { selection.remove(book.id) } else { selection.insert(book.id) }
        } else {
            #if os(tvOS)
            if opened == nil, flight != nil {
                flight?.selectedOnShelf = book.id
                return
            }
            #endif
            open(book)
        }
    }

    /// A click on a row of the list opens the book, as a tap on a cover does. On the Mac, where Settings › Library
    /// says so (off by default: the card is one press away in the Select bar), a single click shows the book's card
    /// and a double-click opens the book, as rows open in Finder; the card waits out the double-click time, so a
    /// double-click never flashes it. Keys, VoiceOver, Select mode and Control-click act as a tap does.
    private func listClick(_ book: Book) {
        #if os(macOS)
        if settings.listClickShowsCard, !selecting, heldBook == nil, let event = NSApp.currentEvent,
           event.type == .leftMouseUp || event.type == .leftMouseDown, !event.modifierFlags.contains(.control) {
            pendingCard?.cancel()
            pendingCard = nil
            guard event.clickCount < 2 else {
                tap(book)
                return
            }
            pendingCard = Task {
                try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                guard !Task.isCancelled, !selecting, opened == nil, flight == nil else { return }
                card = book
            }
            return
        }
        #endif
        tap(book)
    }

    // MARK: Opening and closing a book

    private func withoutAnimation(_ change: () -> Void) {
        // The reader is put in place (or taken away) under the open page, so the stack's own slide must not run.
        #if os(iOS) || os(visionOS)
        UIView.setAnimationsEnabled(false)
        #endif
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
        #if os(iOS) || os(visionOS)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { UIView.setAnimationsEnabled(true) }
        #endif
    }

    private func snapshotOpening(_ model: ReaderModel, block: Int) async -> Image? {
        await ReaderSnapshot.openingImage(model: model, block: block, settings: settings, environment: environment,
                                          window: frames.window, topInset: frames.topInset, bottomInset: frames.bottomInset,
                                          fold: frames.fold)
    }

    private func snapshotClosing(_ model: ReaderModel, block: Int, viewTop: CGFloat?) -> Image? {
        ReaderSnapshot.closingImage(model: model, block: block, viewTop: viewTop, cachedLayout: model.currentFlowLayout,
                                    settings: settings, environment: environment, window: frames.window,
                                    topInset: frames.topInset, bottomInset: frames.bottomInset, fold: frames.fold)
    }

    /// Closes the open book, its place kept, and opens `book`, at `place` when given (another device's).
    private func continueReading(_ book: Book, at place: ReadingPosition?, listen: Bool = false) {
        guard opened != nil else {
            open(book, at: place, listen: listen)
            return
        }
        reading?.save(.stop)
        withoutAnimation {
            opened = nil
            reading = nil
        }
        Task {
            // The reader leaves first; the next one comes in after it.
            try? await Task.sleep(for: .milliseconds(450))
            open(book, at: place, listen: listen)
        }
    }

    /// Looks for the words of the shelf's search in the text of the books the filters show, in the shelf's order.
    private func runTextSearch() {
        textSearch.run(settings.query.search, in: textSearchShelf)
    }

    /// The books the search looks through: those the filters show, in their order, whatever the words typed.
    private var textSearchShelf: [Book] {
        var shown = settings.query
        shown.search = ""
        return shown.apply(to: store.books, progress: { sync?.progress(of: $0) ?? $0.progress })
    }

    /// Which books the search looks through; only looked at while there are words to look for.
    private var textSearchBooks: Set<Book.ID> {
        ShelfTextSearch.isLongEnough(settings.query.search) ? Set(textSearchShelf.map(\.id)) : []
    }

    /// The book comes off the shelf and opens (see `BookFlightView`); the reader is put in place under the open page.
    /// `place` opens it there instead of at its saved place: another device's, from the offer to continue, or with
    /// `jump` a find of the search through the books' text, which the reader can go back from to their own place;
    /// `query`, the words of that search, opens it stepping through their finds with "Return to where I was".
    private func open(_ book: Book, at place: ReadingPosition? = nil, jump: Bool = false, query: String? = nil,
                      listen: Bool = false) {
        guard flight == nil else { return }
        orderHold.hold(visible.map(\.id))
        let model = ReaderModel(bookID: book.id, store: store)
        model.startPlace = place
        model.startIsJump = jump && place != nil
        model.startQuery = model.startIsJump ? query : nil
        model.listenOnOpen = listen
        reading = model
        // A book whose files are still in the sync folder opens at once; the reader downloads them first.
        let ready = !(sync?.needsFiles(book) ?? false)
        guard ready, let from = frames.rects[book.id], from.width > 1 else {
            opened = book.id
            return
        }
        let spread = ReaderSnapshot.showsSpread(settings: settings, environment: environment, window: frames.window, fold: frames.fold)
        if reduceMotion {
            // No flight: the open page fades in over the shelf, and the reader is put in place under it.
            flight = BookFlight(book: book, from: from, progress: 1, opacity: 0, page: nil, spread: spread)
            Task {
                await model.open()
                if book.position != nil || place != nil, flight?.book.id == book.id {
                    let image = await snapshotOpening(model, block: model.landing)
                    if flight?.book.id == book.id { flight?.page = image }
                }
                guard flight?.book.id == book.id else { return }
                withAnimation(.easeInOut(duration: 0.3)) { flight?.opacity = 1 } completion: {
                    withoutAnimation { opened = book.id }
                    Task {
                        // The page fades into the reader once the reader has drawn its first screen (at most
                        // 250 ms): never into paper, nor into what the view showed before.
                        await model.firstFrame.wait(upTo: FirstFrameGate.standardCap)
                        withAnimation(.easeOut(duration: 0.28)) { flight?.opacity = 0 } completion: { flight = nil }
                    }
                }
            }
            return
        }
        flight = BookFlight(book: book, from: from, progress: 0, opacity: 1, page: nil, spread: spread)
        // The text is read while the cover turns, and goes onto the page as soon as it is there.
        Task {
            await model.open()
            guard book.position != nil || place != nil, flight?.book.id == book.id else { return }
            let image = await snapshotOpening(model, block: model.landing)
            if flight?.book.id == book.id { flight?.page = image }
        }
        withAnimation(.linear(duration: 1.0)) {
            flight?.progress = 1
        } completion: {
            withoutAnimation { opened = book.id }
            Task {
                // The page dissolves into the reader once the reader has drawn its first screen, at most 250 ms
                //: a dissolve over a reader still empty, or still showing what its view
                // showed before, lets that show through the fading page.
                await model.firstFrame.wait(upTo: FirstFrameGate.standardCap)
                withAnimation(.easeOut(duration: 0.28)) { flight?.opacity = 0 } completion: { flight = nil }
            }
        }
    }

    /// The book another device merged the open book into, a book of the same files (`SyncEngine.mergedWhileOpen`).
    private var openedKeeper: Book.ID? { opened.flatMap { sync?.engine.mergedWhileOpen[$0] } }

    /// The open book was merged into `keeperID` on another device: the reader goes on in that book, at the place
    /// reached here.
    private func goOn(in keeperID: Book.ID?) {
        guard let keeperID, let merged = opened, let sync else { return }
        reading?.save(.stop)
        Task {
            let place = await sync.engine.keeperPlace(ofMerged: merged)
            guard opened == merged else { return }
            opened = nil
            try? await Task.sleep(for: .milliseconds(600))
            for _ in 0..<40 where flight != nil { try? await Task.sleep(for: .milliseconds(100)) }
            if let keeper = store.book(keeperID) { open(keeper, at: place) }
        }
    }

    /// The same film backwards: the page pulls back into the open book, the pages and the cover close,
    /// and the book returns to its place, wherever that now is on the shelf.
    private func close() {
        guard flight == nil, let id = opened, let book = store.book(id), let known = frames.rects[id] else {
            reading?.save(.stop)
            reading = nil
            opened = nil
            return
        }
        reading?.save(.stop)
        let page = reading.flatMap {
            $0.bookID == id ? snapshotClosing($0, block: $0.currentBlock, viewTop: settings.readerMode == .pages ? nil : $0.viewTop) : nil
        }
        flight = BookFlight(book: store.book(id) ?? book, from: known, progress: 1, opacity: 0, page: page,
                            spread: ReaderSnapshot.showsSpread(settings: settings, environment: environment, window: frames.window, fold: frames.fold))
        withAnimation(.easeIn(duration: 0.16)) {
            flight?.opacity = 1
        } completion: {
            withoutAnimation { opened = nil }
            Task {
                // The shelf holds its order, so the book returns to the place it left; aim at it as laid out now.
                try? await Task.sleep(for: .milliseconds(90))
                if reduceMotion {
                    // No flight: the page fades out over the shelf.
                    withAnimation(.easeInOut(duration: 0.3)) { flight?.opacity = 0 } completion: { finishClosing() }
                    return
                }
                if let fresh = frames.rects[id] { flight?.from = fresh }
                if let fresh = store.book(id) { flight?.book = fresh }
                withAnimation(.linear(duration: 1.0)) { flight?.progress = 0 } completion: { finishClosing() }
            }
        }
    }

    private func finishClosing() {
        #if os(tvOS)
        let selected = flight?.selectedOnShelf
        #endif
        flight = nil
        reading = nil
        #if os(tvOS)
        if let selected, shelfStill, !showSettings, let book = store.book(selected) { open(book) }
        #endif
    }

    // MARK: Chrome

    /// A button that has no room leaves into "More", always in the same order (see `ShelfBarFit`). Import stays.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        let fit = fit
        ToolbarItem(placement: .primaryAction) {
            importMenu
        }
        if controls == .side {
            ToolbarItem(placement: Self.barPlacement) { filterMenu.barTint() }
        }
        if fit < .noSlider {
            ToolbarItem(placement: Self.barPlacement) { sizeSlider.barTint() }
        }
        if fit < .noLook {
            ToolbarItem(placement: Self.barPlacement) { lookMenu.barTint() }
        }
        if fit < .noSort {
            ToolbarItem(placement: Self.barPlacement) {
                Menu { sortPicker.pickerStyle(.inline) } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                    .barTint()
            }
        }
        if fit < .viewButton, controls == .bottom {
            ToolbarItem(placement: Self.barPlacement) { layoutSegments.barTint() }
        } else if fit < .noView {
            ToolbarItem(placement: Self.barPlacement) { layoutButton.barTint() }
        }
        if fit < .noSelect {
            ToolbarItem(placement: Self.barPlacement) { selectButton.barTint() }
        }
        #if os(iOS) || os(visionOS)
        if fit == .everything {
            ToolbarItem(placement: Self.barPlacement) { settingsButton.barTint() }
        }
        #endif
        if offersSyncButton {
            ToolbarItem(placement: Self.barPlacement) { syncButton }
        }
        if showsMore {
            ToolbarItem(placement: Self.barPlacement) { moreMenu(fit).barTint() }
        }
    }

    #if os(tvOS)
    /// Apple TV's bar: every choice of the shelf, the cover size as a menu (no slider for the remote), Settings and
    /// Sync. There is no Import: Apple TV has no Files, and its books come from the other devices.
    @ToolbarContentBuilder
    private var tvToolbar: some ToolbarContent {
        // Apple TV's bar gives each item a set width: the symbols alone, their names for VoiceOver.
        // The way the shelf looks on the left, what is done with it on the right: the name stays clear between them.
        ToolbarItemGroup(placement: .topBarLeading) {
            let grid = settings.shelfLayout == .grid
            // A menu in Apple TV's bar takes the remote's focus but never opens on select (tvOS 27): the bar's
            // choices are buttons that open them as a card over the shelf (`tvChoicesCard`).
            Button { tvChoices = .look } label: { TVBarSymbol(settings.appLook.symbol, name: String(localized: "App look")) }
            Button { tvChoices = .sort } label: { TVBarSymbol("arrow.up.arrow.down", name: String(localized: "Sort")) }
            Button { settings.shelfLayout = grid ? .list : .grid } label: {
                TVBarSymbol(grid ? "list.bullet" : "square.grid.2x2", name: grid ? String(localized: "List") : String(localized: "Covers"))
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { if selecting { endSelection() } else { selecting = true } } label: {
                TVBarSymbol("checkmark.circle", name: selecting ? String(localized: "Done") : String(localized: "Select"))
            }
            .disabled(store.books.isEmpty)
            Button {
                settingsAt = nil
                showSettings = true
            } label: { TVBarSymbol("gearshape", name: String(localized: "Settings")) }
            if offersSyncButton { syncButton }
            Button { tvChoices = .more } label: { TVBarSymbol("ellipsis.circle", name: String(localized: "More")) }
        }
    }

    /// The choices of one of the bar's buttons, as the menu would hold them. Picking a look or an order closes the
    /// card, as a menu closes; More stays open for its next choice, and Back closes it.
    private func tvChoicesCard(_ choices: TVBarChoices) -> some View {
        NavigationStack {
            Form {
                switch choices {
                case .look:
                    ForEach(AppLook.allCases) { look in
                        TVChoiceRow(look.label, systemImage: look.symbol, chosen: settings.appLook == look) {
                            settings.appLook = look
                            tvChoices = nil
                        }
                    }
                case .sort:
                    // The orders as the Sort menu lists them elsewhere (`sortPicker`).
                    ForEach([ShelfSort.recent, .added, .title, .author, .series, .progress]) { sort in
                        TVChoiceRow(sort.label, chosen: settings.query.sort == sort) {
                            settings.query.sort = sort
                            tvChoices = nil
                        }
                    }
                case .more: moreMenuItems(.noSlider)
                }
            }
            .navigationTitle(choices.title)
        }
        .tint(settings.accent.tint)
        .preferredColorScheme(settings.appLook.colorScheme)
    }
    #endif

    /// The same bar with every item ranked, so that where the system is short of room (a narrow window, the column
    /// of bars on a shut foldable) items leave in the order the bar's own fitting uses: the size slider first,
    /// then the look, sorting, the view switch, Settings, and Select last. Import and More always stay.
    #if !os(tvOS)
    @available(iOS 27.0, macOS 27.0, *)
    @available(visionOS, unavailable)
    @ToolbarContentBuilder
    private var rankedToolbar: some ToolbarContent {
        let fit = fit
        ToolbarItem(placement: .primaryAction) {
            importMenu
        }
        .visibilityPriority(.high)
        if controls == .side {
            ToolbarItem(placement: Self.barPlacement) { filterMenu.barTint() }
                .visibilityPriority(.high)
        }
        if fit < .noSlider {
            ToolbarItem(placement: Self.barPlacement) { sizeSlider.barTint() }
                .visibilityPriority(ToolbarRank.priority(5))
        }
        if fit < .noLook {
            ToolbarItem(placement: Self.barPlacement) { lookMenu.barTint() }
                .visibilityPriority(ToolbarRank.priority(4))
        }
        if fit < .noSort {
            ToolbarItem(placement: Self.barPlacement) {
                Menu { sortPicker.pickerStyle(.inline) } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                    .barTint()
            }
            .visibilityPriority(ToolbarRank.priority(3))
        }
        if fit < .viewButton, controls == .bottom {
            ToolbarItem(placement: Self.barPlacement) { layoutSegments.barTint() }
                .visibilityPriority(ToolbarRank.priority(2))
        } else if fit < .noView {
            ToolbarItem(placement: Self.barPlacement) { layoutButton.barTint() }
                .visibilityPriority(ToolbarRank.priority(2))
        }
        if fit < .noSelect {
            ToolbarItem(placement: Self.barPlacement) { selectButton.barTint() }
                .visibilityPriority(ToolbarRank.priority(0))
        }
        #if os(iOS) || os(visionOS)
        if fit == .everything {
            ToolbarItem(placement: Self.barPlacement) { settingsButton.barTint() }
                .visibilityPriority(ToolbarRank.priority(1))
        }
        #endif
        if offersSyncButton {
            ToolbarItem(placement: Self.barPlacement) { syncButton }
                .visibilityPriority(.high)
        }
        if showsMore {
            ToolbarItem(placement: Self.barPlacement) { moreMenu(fit).barTint() }
                .visibilityPriority(.high)
        }
    }
    #endif

    /// Adding books: always there and always the same button. An import already running (one asked for at launch,
    /// a watched folder) shows its own bar; it never turns this button into a spinner or disables it, which made
    /// "+ › Books…" do nothing while the shelf was still taking in other files.
    private var importMenu: some View {
        Menu {
            Button("Books…", systemImage: "doc") { importing = .files }
            Button("Folder…", systemImage: "folder") { importing = .folder }
        } label: {
            // The system's file picker takes a few seconds to come up the first time; until it does, the button
            // shows it is opening, so the choice is not taken for a miss and tapped again.
            // A bar draws a label's symbol, not a progress view, so the symbol itself shows the waiting.
            Label("Import", systemImage: importing != nil ? "progress.indicator" : "plus")
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: importing != nil)
        }
        .barTint()
    }

    #if os(iOS) || os(visionOS)
    private static let barPlacement = ToolbarItemPlacement.topBarTrailing
    #else
    private static let barPlacement = ToolbarItemPlacement.automatic
    #endif

    /// The items that left the bar, in the same order as on it.
    private func moreMenu(_ fit: ShelfBarFit) -> some View {
        Menu { moreMenuItems(fit) } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private func moreMenuItems(_ fit: ShelfBarFit) -> some View {
        @Bindable var settings = settings
            if fit >= .noSlider {
                #if os(tvOS)
                // On Apple TV's card (`tvChoicesCard`) the sizes are rows under their name, the one in use ticked.
                Section("Cover size") {
                    let size = Self.nearestSize(settings.coverWidth)
                    TVChoiceRow(String(localized: "Small"), chosen: size == 104) { settings.coverWidth = 104 }
                    TVChoiceRow(String(localized: "Medium"), chosen: size == 132) { settings.coverWidth = 132 }
                    TVChoiceRow(String(localized: "Large"), chosen: size == 172) { settings.coverWidth = 172 }
                }
                #else
                // The slider has no place in a menu: the three sizes the slider runs through instead.
                Picker("Cover size", selection: Binding(get: { Self.nearestSize(settings.coverWidth) },
                                                        set: { settings.coverWidth = $0 })) {
                    Text("Small").tag(104.0)
                    Text("Medium").tag(132.0)
                    Text("Large").tag(172.0)
                }
                .pickerStyle(.menu)
                #endif
            }
            if fit >= .noLook { lookPicker.pickerStyle(.menu) }
            if fit >= .noSort { sortPicker.pickerStyle(.menu) }
            if fit >= .noView {
                Picker("View", selection: $settings.shelfLayout) {
                    Label("Covers", systemImage: "square.grid.2x2").tag(ShelfLayout.grid)
                    Label("List", systemImage: "list.bullet").tag(ShelfLayout.list)
                }
                .pickerStyle(.menu)
            }
            if fit >= .noSelect { selectButton }
            if offersRecentlyDeleted {
                Divider()
                #if os(tvOS)
                // Apple TV shows these choices on a card (`tvChoicesCard`): Recently Deleted opens inside it, as a
                // second card cannot come up over the first.
                NavigationLink { RecentlyDeletedView() } label: { Label("Recently Deleted", systemImage: "trash") }
                #else
                Button("Recently Deleted", systemImage: "trash") { showRecentlyDeleted = true }
                #endif
            }
            #if os(iOS) || os(visionOS)
            // With everything on the bar, Settings is there too.
            if fit > .everything {
                Divider()
                settingsButton
            }
            if offersRateApp {
                Divider()
                RateAppButton()
            }
            #endif
    }

    /// The menu's cover size closest to the one the slider set.
    private static func nearestSize(_ width: Double) -> Double {
        [104.0, 132.0, 172.0].min { abs($0 - width) < abs($1 - width) } ?? 132
    }

    private var sizeSlider: some View {
        @Bindable var settings = settings
        return Slider(value: $settings.coverWidth, in: 96...200) {
            Text("Cover size")
        } minimumValueLabel: {
            Image(systemName: "book.closed").font(.caption2)
        } maximumValueLabel: {
            Image(systemName: "book.closed").font(.body)
        }
        .scaledFrame(width: 180)
        // The book signs at both ends stay inside the rounded glass of the bar, clear of its curve.
        .padding(.horizontal, 10)
    }

    /// Day, night or the system's look for the library, on the shelf itself: the choice Settings › Appearance has.
    private var lookMenu: some View {
        Menu { lookPicker.pickerStyle(.inline) } label: { Label("App look", systemImage: settings.appLook.symbol) }
    }

    private var lookPicker: some View {
        @Bindable var settings = settings
        return Picker("App look", selection: $settings.appLook) {
            ForEach(AppLook.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
        }
    }

    /// The line over the books: the order they are in, which is also the way to change it, and the legend of the
    /// status colours and the cover signs. Every device names its order, so two that differ are seen to differ.
    private var orderLine: some View {
        HStack(spacing: 12) {
            Menu { sortPicker.pickerStyle(.inline) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.arrow.down")
                    Text("Sorted by \(settings.query.sort.label)")
                        .contentTransition(.interpolate)
                    Image(systemName: "chevron.down").imageScale(.small).fontWeight(.semibold)
                }
                .animation(.snappy, value: settings.query.sort)
            }
            .menuIndicator(.hidden)
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityIdentifier("shelf.sortLine")
            Spacer(minLength: 0)
            Button("Cover Signs", systemImage: "info.circle") { sync?.showsCoverSigns = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("shelf.legend")
        }
        .font(.footnote)
    }

    private var sortPicker: some View {
        @Bindable var settings = settings
        return Picker("Sort by", selection: $settings.query.sort) {
            Text("Last read").tag(ShelfSort.recent)
            Text("Date added").tag(ShelfSort.added)
            Text("Title").tag(ShelfSort.title)
            Text("Author").tag(ShelfSort.author)
            Text("Series").tag(ShelfSort.series)
            Text("Progress").tag(ShelfSort.progress)
        }
    }

    /// Covers or list as two buttons of the bar, the one in use marked by a soft disc of the accent
    /// (`switchedOn`): the system's segmented control drew a capsule of glass of its own inside the bar's glass.
    private var layoutSegments: some View {
        let grid = settings.shelfLayout == .grid
        return HStack(spacing: 0) {
            Button("Covers", systemImage: "square.grid.2x2") { settings.shelfLayout = .grid }
                .switchedOn(grid)
            Button("List", systemImage: "list.bullet") { settings.shelfLayout = .list }
                .switchedOn(!grid)
        }
        .labelStyle(.iconOnly)
    }

    /// The view switch as one button: it shows the other layout and switches to it.
    private var layoutButton: some View {
        let grid = settings.shelfLayout == .grid
        return Button(grid ? "List" : "Covers", systemImage: grid ? "list.bullet" : "square.grid.2x2") {
            settings.shelfLayout = grid ? .list : .grid
        }
    }

    /// The status chips as one button of the bar, for the column of bars on the right edge of a shut foldable:
    /// each status with its count, ticked while its books are shown.
    private var filterMenu: some View {
        Menu {
            ForEach(ReadingStatus.allCases) { status in
                let count = store.books.count { $0.status == status }
                Toggle(isOn: Binding(get: { !settings.query.hidden.contains(status) },
                                     set: { shown in
                                         if shown { settings.query.hidden.remove(status) } else { settings.query.hidden.insert(status) }
                                     })) {
                    Label("\(status.label) \(count)", systemImage: status.symbol)
                }
            }
        } label: {
            Label("Filter", systemImage: settings.query.hidden.isEmpty ? "line.3.horizontal.decrease.circle"
                                                                        : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private var selectButton: some View {
        Button(selecting ? "Done" : "Select", systemImage: "checkmark.circle") {
            if selecting { endSelection() } else { selecting = true }
        }
        .disabled(store.books.isEmpty)
    }

    #if os(iOS) || os(visionOS) || os(tvOS)
    private var settingsButton: some View {
        Button("Settings", systemImage: "gearshape") {
            settingsAt = nil
            showSettings = true
        }
    }
    #endif

    // MARK: Sync line

    /// What the line over the books says of the sync now; nil while a sync runs, so the line keeps what it said
    /// instead of blinking at every try. Sync off is told at once, and so is its end.
    private var currentSyncNote: SyncNote?? {
        guard let sync, !UITestMode.isOn, !SyncCenter.disabledLocally else { return .some(nil) }
        if !sync.isOn { return SyncNote(text: String(localized: "Sync is off"), off: true) }
        // A try while waiting for a connection keeps the quiet line, so it does not blink at every retry.
        if sync.syncing || sync.engine.syncing { return syncNote?.off == true && !sync.waitsForConnection ? .some(nil) : nil }
        // Away from the network or the home server: a quiet line, not an error.
        if sync.waitsForConnection { return SyncNote(text: String(localized: "Offline · will sync when connected"), off: true) }
        return sync.hasProblem ? SyncNote(text: sync.status(), off: false) : .some(nil)
    }

    /// The line over the books while the library isn't syncing: sync is off, or its setup or its last sync went
    /// wrong, in the words Settings uses. It opens Settings.
    @ViewBuilder
    private func syncNoteRow(_ note: SyncNote) -> some View {
        let label = HStack(spacing: 10) {
            Image(systemName: note.off ? "icloud.slash" : "exclamationmark.icloud")
                .foregroundStyle(note.off ? Color.secondary : Color.red)
            VStack(alignment: .leading, spacing: 2) {
                if !note.off { Text("Sync").font(.subheadline.weight(.semibold)) }
                Text(note.text)
                    .font(.subheadline)
                    .foregroundStyle(note.off ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        #if os(macOS)
        SettingsLink { label }
            .buttonStyle(.pressable)
        #else
        Button {
            settingsAt = .sync
            showSettings = true
        } label: {
            label
        }
        .buttonStyle(.pressable)
        #endif
    }

    /// The line over the books while a library file cannot be read: nothing is deleted and sync waits meanwhile.
    /// "Try Again" reads it once more; the store also tries at each save and each sync.
    private var unreadableRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("The library file can't be read right now").font(.subheadline.weight(.semibold))
                Text("Nothing is deleted meanwhile and sync waits. Books you add are kept beside it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Try Again") { store.retryStoredLibrary() }
                .buttonStyle(.pressable)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// Floating bar for the chosen books, drawn as the reader's row along the bottom (`GlassControls`): one capsule
    /// of glass, each action a control of the row's size with its name under it while "Button labels" is on.
    private var selectionBar: some View {
        let ids = selection
        let actions = bookActions(for: ids)
        return GlassControls(spacing: 4) {
            Text(ids.isEmpty ? String(localized: "Choose books") : String(localized: "\(ids.count) selected"))
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                // The number rolls to the next one as books are chosen.
                .contentTransition(.numericText(value: Double(ids.count)))
                .animation(.snappy, value: ids.count)
                .fixedSize()
                .padding(.leading, 12)
                .modifier(GlassBar())
                .accessibilityIdentifier("shelf.selectionCount")
            Spacer(minLength: 0)
            // As many actions as the bar has room for; the rest in "More".
            ViewThatFits(in: .horizontal) {
                ForEach((0...actions.count).reversed(), id: \.self) { kept in
                    selectionControls(actions, keeping: kept, for: ids)
                }
            }
            // Offered all the room the count and Done leave, before the spacer: else the stack would offer it only
            // half and actions that fit would go into More.
            .layoutPriority(1)
            .disabled(ids.isEmpty)
            // "Remove N books?" comes out of the actions it was asked from.
            .modifier(RemoveBooksQuestion(count: removing.count, isPresented: Binding(get: { confirmRemove && selecting },
                                                                                      set: { confirmRemove = $0 })) {
                removeChecked = removing
            })
            Button("Done", systemImage: "checkmark") { endSelection() }
        }
        // In the primary colour, as the reader's row is: small accent-coloured names on clear glass could not be
        // read over a bright cover. Remove keeps its own red.
        .tint(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shelf.selectionBar")
        .padding(.horizontal, 16).padding(.bottom, 8)
        .frame(maxWidth: 520)
        // The line told over the shelf (`noticeView`) stands above the bar, whatever the text size makes its height.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { selectionBarHeight = $0 }
    }

    /// The bar's actions with the `kept` most needed on the bar itself, in the bar's order, and the others in "More".
    private func selectionControls(_ actions: [BookAction], keeping kept: Int, for ids: Set<Book.ID>) -> some View {
        let onBar = Set(BookAction.priority.filter(actions.contains).prefix(kept))
        let inMore = actions.filter { !onBar.contains($0) }
        // Each control is the row's own circle (`GlassControls`), spaced as the reader's row spaces them.
        return HStack(spacing: 4) {
            ForEach(actions.filter(onBar.contains), id: \.self) { bookControl($0, for: ids) }
            if !inMore.isEmpty {
                Menu {
                    ForEach(inMore, id: \.self) { bookControl($0, for: ids) }
                        .labelStyle(.titleAndIcon)
                } label: { Label("More", systemImage: "ellipsis") }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var noticeView: some View {
        if let notice {
            HStack(spacing: 14) {
                Text(notice.text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("shelf.notice")
                if let action = notice.action {
                    Button(action.label) {
                        withAnimation { self.notice = nil }
                        Task { await action.run() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(settings.accent.tint)
                    .buttonStyle(.pressable)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .floatingGlass(interactive: notice.action != nil)
            // It lights in and out as glass does, rather than sliding as a flat block.
            .glassEffectTransition(.materialize)
            .padding(.horizontal, 16)
            // Over the Select bar, as far above it as it stands from the bottom.
            .padding(.bottom, selecting ? selectionBarHeight + 12 : 16)
            .frame(maxWidth: 560)
            .task(id: notice.id) {
                // A line with a button stays longer, so there is time to press it.
                try? await Task.sleep(for: .seconds(notice.action == nil ? 3 : 7))
                withAnimation { if self.notice?.id == notice.id { self.notice = nil } }
            }
        }
    }

    /// Says what a Remove took off the shelf, with "Undo" when every book is in Recently Deleted here.
    private func tellRemoved(_ removal: Removal) {
        let text = removal.books.count == 1 ? String(localized: "Removed “\(removal.title)”")
                                            : String(localized: "Books removed: \(removal.books.count)")
        guard removal.undoable else { return show(text) }
        show(text, action: String(localized: "Undo")) { store.undo(removal) }
    }

    private func show(_ text: String, action label: String? = nil, run: (() async -> Void)? = nil) {
        let action = label.flatMap { label in run.map { ShelfNotice.Action(label: label, run: $0) } }
        withAnimation(reduceMotion ? nil : .default) { notice = ShelfNotice(text: text, action: action) }
    }

    private func endSelection() {
        withAnimation(selectMotion) {
            selecting = false
            selection = []
        }
        heldBook = nil
    }

    private func runImport(_ urls: [URL]) async {
        let (files, folders) = LibraryStore.importItems(urls)
        // Folder access must stay open while the files inside are copied.
        let scopes = folders.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        guard !files.isEmpty else {
            if !folders.isEmpty { show(String(localized: "No books found in that folder")) }
            return
        }
        let grouping = settings.grouping
        let report = await store.importFiles(files, grouping: grouping)
        tell(report, grouping: grouping)
    }

    /// A file handed to the app from Files, Finder or another app's "Open in". Files that come together are
    /// asked about once, unless Settings says what to do; a file already in the library opens there. On iOS a file
    /// may arrive as a copy in the app's Inbox, which is removed once it is in the library or the viewer.
    private func openExternal(_ url: URL) {
        // A widget's tap: the book it shows opens where it was left.
        if let id = WidgetLink.book(from: url) {
            if opened != id, let book = store.book(id) { continueReading(book, at: nil) }
            return
        }
        // A library archive from another device: looked at, then imported when the reader says so.
        if LibraryArchive.isArchive(url) {
            Task {
                await archiveImport.pick(url, store: store)
                if archiveImport.findings == nil, let line = archiveImport.result { show(line) }
            }
            return
        }
        // A file opened while another is being viewed takes its place: the viewer closes, its place kept.
        #if os(iOS) || os(visionOS)
        opener.viewer = nil
        #endif
        // A file of a library book that is missing here fills it first: the book then opens.
        let sync = sync
        opener.fill = sync.map { center in { url in await center.fill(from: url) } }
        opener.receive(url, store: store) { route, urls in routeExternal(route, files: urls) }
    }

    /// Carries out what `ExternalOpenRouter` decided. `files` are the files it was about, for the Inbox.
    private func routeExternal(_ route: ExternalOpenRoute, files: [URL]) {
        switch route {
        case .openInLibrary(let id):
            ExternalOpener.removeInboxCopies(files)
            if let book = store.book(id) { continueReading(book, at: nil) }
        case .ask(let asked, let known):
            opener.question = ExternalOpener.Question(files: asked, known: known)
            // The files already in the library are not needed any more.
            ExternalOpener.removeInboxCopies(files.filter { url in !asked.contains { $0.url == url } })
        case .add(let urls):
            Task {
                await runImport(urls)
                ExternalOpener.removeInboxCopies(urls)
            }
        case .view(let url):
            startViewer([url])
        case .pick(let urls):
            startViewer(urls)
        case .nothing:
            ExternalOpener.removeInboxCopies(files)
            show(String(localized: "No books to open"))
        case .askRestore(let books, let found):
            opener.restore = ExternalOpener.RestoreQuestion(books: books, files: found)
        }
    }

    /// "Restore": the removed books come back with their places and notes; the other files go on as they would have.
    private func restoreFromExternal(_ question: ExternalOpener.RestoreQuestion) {
        let restored = question.books.filter { store.restore($0) }
        routeExternal(ExternalOpenRouter.afterRestore(question.files, restored: restored, choice: opener.preference.choice),
                      files: question.files.map(\.url))
    }

    /// Opens files in the viewer: over the shelf on iPhone and iPad, in a window of its own on the Mac.
    private func startViewer(_ urls: [URL]) {
        let session = ViewerSession(sources: urls)
        #if os(macOS)
        ViewerHub.shared.register(session)
        openWindow(id: ViewerScene.windowID, value: session.id)
        #else
        opener.viewer = session
        #endif
    }

    /// A book went into the library from a viewer: the line about the import, then the book opens.
    private func takeAddedFromViewer() {
        guard let added = ViewerHub.shared.takeAdded() else { return }
        tell(added.report, grouping: added.grouping)
        if let id = added.book, let book = store.book(id) { continueReading(book, at: nil) }
    }

    /// Says what an import did, in one line at the bottom, and asks about files that may belong to a book.
    private func tell(_ report: ImportReport, grouping: Bool?) {
        var lines: [String] = []
        var action: (label: String, run: () async -> Void)?
        if !report.attachedTo.isEmpty {
            lines.append(joinedLine(report.attachedTo.map { ($0.file, $0.book) }))
            let attached = report.attachedTo.map(\.file)
            action = (String(localized: "Keep separate"), { await keepSeparate(attached) })
        } else if grouping == false, !report.separate.isEmpty {
            let separate = report.separate
            lines.append(separate.count == 1
                         ? String(localized: "Added \(store.book(separate[0].book)?.title ?? separate[0].fileName) as a separate book")
                         : String(localized: "Added \(separate.count) books as separate books"))
            action = (String(localized: "Group"), { await group(separate) })
        }
        // Books added that the line above does not already tell about.
        let told = action == nil ? 0 : (report.attachedTo.isEmpty ? report.separate.count : 0)
        let others = report.added - told
        if others > 0 {
            lines.append(lines.isEmpty ? String(localized: "\(others) added") : String(localized: "\(others) more added"))
        }
        // Import only adds: a file whose bytes are already in the library was skipped, and the line says where it is.
        let present = report.alreadyThere
        if present.count == 1 {
            lines.append(String(localized: "\(present[0].title) is already in the library"))
        } else if present.count > 1 {
            lines.append(String(localized: "\(present.count) already in the library"))
        }
        // Locked books and archives that gave nothing are told apart from files that are only unreadable.
        let protected = report.protectedCount
        let archives = report.archiveSkips
        let unreadable = report.skipped.count - protected - archives.count
        if protected > 0 {
            lines.append(protected == 1 ? String(localized: "1 protected book can't be opened")
                                        : String(localized: "\(protected) protected books can't be opened"))
        }
        if archives.count == 1, let message = archives[0].message {
            lines.append(String(localized: "\(archives[0].name): \(message)"))
        } else if archives.count > 1 {
            lines.append(String(localized: "\(archives.count) archives gave no books"))
        }
        if unreadable > 0 { lines.append(String(localized: "\(unreadable) could not be opened")) }
        if !lines.isEmpty { show(lines.joined(separator: ". "), action: action?.label, run: action?.run) }
        // Not sure, or not decided yet whether to keep files of one book together: ask once.
        // A question still waiting from an earlier import is kept: these files join it or wait their turn.
        if grouping == true, !report.unsure.isEmpty {
            questions.add(SameBookQuestion(files: report.unsure, decides: false))
        } else if grouping == nil, !report.separate.isEmpty {
            questions.add(SameBookQuestion(files: report.separate, decides: true))
        }
    }

    /// "Added chapters 2141–2190 to The Lantern Road", or how many books got chapters when there are several.
    private func joinedLine(_ files: [(file: UUID, book: Book.ID)]) -> String {
        var books: [Book.ID] = []
        for item in files where !books.contains(item.book) { books.append(item.book) }
        guard books.count == 1, let book = store.book(books[0]) else {
            return String(localized: "Added chapters to \(books.count) books")
        }
        let ranges = files.compactMap { book.chapterRange(ofFile: $0.file) }
        guard let first = ranges.map(\.lowerBound).min(), let last = ranges.map(\.upperBound).max(), last > first else {
            return String(localized: "Added a file to \(book.title)")
        }
        return last - first == 1
            ? String(localized: "Added chapter \(first + 1) to \(book.title)")
            : String(localized: "Added chapters \(first + 1)–\(last) to \(book.title)")
    }

    /// Undoes the joining of just-imported files: each becomes a book of its own again.
    private func keepSeparate(_ files: [UUID]) async {
        var split = 0
        for file in files where await store.splitOff(fileID: file) != nil { split += 1 }
        guard split > 0 else { return }
        show(split == 1 ? String(localized: "Kept as a separate book") : String(localized: "Kept as \(split) separate books"))
    }

    /// Joins files that were added on their own to the books they look like.
    private func group(_ files: [ImportReport.Separate]) async {
        var joined: [(file: UUID, book: Book.ID)] = []
        // A file can look like a book that was itself added a moment ago and has just been joined to another;
        // it then goes to the book that one went into.
        var wentInto: [Book.ID: Book.ID] = [:]
        for item in files {
            var target = item.matchedBook
            var steps = 0
            while let next = wentInto[target], steps < files.count { target = next; steps += 1 }
            guard await store.attachSeparate(fileID: item.file, to: target) else { continue }
            wentInto[item.book] = target
            joined.append((item.file, target))
        }
        guard !joined.isEmpty else { return }
        show(joinedLine(joined), action: String(localized: "Keep separate"), run: { await keepSeparate(joined.map(\.file)) })
    }

    private func answer(_ question: SameBookQuestion, together: Bool) async {
        questions.answered(question)
        // The first answer becomes the rule for later imports; after that the question is only about these files.
        if question.decides, settings.grouping == nil { settings.grouping = together }
        if together { await group(question.files) }
    }
}

/// A line at the bottom of the shelf after something happened, sometimes with a button that undoes or finishes it.
struct ShelfNotice {
    struct Action {
        let label: String
        let run: () async -> Void
    }

    let id = UUID()
    let text: String
    var action: Action?
}

/// Files that might belong to books already on the shelf. Asked about once, after the import.
struct SameBookQuestion {
    let id = UUID()
    var files: [ImportReport.Separate]
    /// The answer also decides, for later imports, whether files of one book are kept together.
    let decides: Bool

    var message: String {
        let first = files[0]
        return files.count == 1
            ? String(localized: "“\(first.fileName)” looks like new chapters of \(first.matchedTitle). Keep them together as one book?")
            : String(localized: "“\(first.fileName)” and \(files.count - 1) more files look like new chapters of books you already have. Keep them together?")
    }

    /// The small print when the answer also becomes the setting for later imports.
    static let note = String(localized: "Your choice applies to future imports. Change it in Settings, under Library.")
}

/// The same-book questions waiting for an answer, first one shown. Files from a later import join the last
/// question of their kind, so no question is ever replaced and lost.
struct SameBookQuestions {
    private(set) var waiting: [SameBookQuestion] = []

    var current: SameBookQuestion? { waiting.first }

    mutating func add(_ question: SameBookQuestion) {
        guard !question.files.isEmpty else { return }
        if let last = waiting.indices.last, waiting[last].decides == question.decides {
            let known = Set(waiting[last].files.map(\.file))
            waiting[last].files += question.files.filter { !known.contains($0.file) }
        } else {
            waiting.append(question)
        }
    }

    mutating func answered(_ question: SameBookQuestion) {
        waiting.removeAll { $0.id == question.id }
    }
}

/// "Same book?" on a plain card over the dimmed shelf: the question, the two answers, and the small print.
struct SameBookCard: View {
    let question: SameBookQuestion
    /// The answer also becomes the rule for later imports.
    var decides: Bool
    let answer: (Bool) -> Void
    #if os(tvOS)
    /// The remote's focus starts on Keep as one book.
    @FocusState private var oneFocused: Bool
    #endif

    var body: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 14) {
                Text("Same book?").font(.title3.weight(.semibold))
                Text(question.message).font(.body).fixedSize(horizontal: false, vertical: true)
                if decides {
                    Text(SameBookQuestion.note).font(.footnote).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 10) {
                    Button { answer(true) } label: {
                        Text("Keep as one book").font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .primaryActionStyle()
                    .keyboardShortcut(.defaultAction)
                    #if os(tvOS)
                    .focused($oneFocused)
                    #endif
                    Button { answer(false) } label: {
                        Text("Add as a separate book").font(.body.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                }
                .controlSize(.large)
                .padding(.top, 4)
            }
            .padding(22)
            .frame(maxWidth: 380)
            .background(Color(light: 0xFFFFFF, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
            .padding(24)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
        #if os(tvOS)
        // Back gives the card's cancel answer, as Escape does: a separate book, nothing joined.
        .takesRemote($oneFocused) { answer(false) }
        #endif
    }
}

/// Status chips: tap one to hide or show books with that status. The choice is remembered.
/// Every chip is seen whole: they wrap onto a second line where one line is too narrow, instead of running off
/// the edge cut ("Fi…"). A chip that shows its books is filled and ticked in its status colour; one that hides them
/// is an empty outline with an empty circle, so on and off read apart at a glance.
struct FilterChips: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings

    var body: some View {
        ChipFlow(spacing: 8) {
            ForEach(ReadingStatus.allCases) { status in
                let hidden = settings.query.hidden.contains(status)
                let count = store.books.count { $0.status == status }
                let colour = status.color(accent: settings.accent.color)
                Button {
                    if hidden { settings.query.hidden.remove(status) } else { settings.query.hidden.insert(status) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: hidden ? "circle" : "checkmark.circle.fill")
                            .foregroundStyle(hidden ? Palette.ink3 : colour)
                            .contentTransition(.symbolEffect(.replace))
                        Text(status.label)
                        Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
                            .contentTransition(.numericText(value: Double(count)))
                    }
                    .font(.subheadline)
                    .lineLimit(1)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .foregroundStyle(hidden ? Palette.ink3 : Palette.ink)
                    .background(hidden ? AnyShapeStyle(Color.clear) : AnyShapeStyle(colour.opacity(0.16)), in: Capsule())
                    .overlay { Capsule().stroke(hidden ? Palette.line : colour.opacity(0.6), lineWidth: 1) }
                    // Only the chip itself animates; the shelf under it changes as it did.
                    .animation(.snappy, value: hidden)
                    .animation(.snappy, value: count)
                }
                .buttonStyle(.pressableTile)
                .sensoryFeedback(.selection, trigger: hidden)
                .accessibilityLabel("\(status.label), \(count)")
                .accessibilityValue(hidden ? "Hidden" : "Shown")
                .accessibilityAddTraits(hidden ? [] : .isSelected)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Lays its views out in lines, left to right, starting a new line when the next one does not fit the width it is
/// given. Each view keeps its own size; one wider than the whole width gets the width alone. Nonisolated: SwiftUI may
/// lay it out while it renders an animation off the main thread (a chip tapped).
nonisolated struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        let width = frames.map(\.maxX).max() ?? 0
        let height = frames.map(\.maxY).max() ?? 0
        // Lines are centred across the width offered, so the whole width is taken when one is offered.
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return width.isFinite ? centred(frames, in: width) : frames
    }

    /// Each line moved to the middle of `width`.
    private func centred(_ frames: [CGRect], in width: CGFloat) -> [CGRect] {
        var out = frames
        var start = 0
        while start < out.count {
            var end = start
            while end + 1 < out.count, out[end + 1].minY == out[start].minY { end += 1 }
            let shift = max(0, (width - out[end].maxX) / 2)
            for index in start...end { out[index].origin.x += shift }
            start = end + 1
        }
        return out
    }
}

struct SelectionMark: View {
    let selected: Bool
    /// One size on every device (the Mac's title style is smaller than a phone's), following the text size.
    @ScaledMetric(relativeTo: .title3) private var side: CGFloat = 24

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: side, weight: .regular))
            .symbolRenderingMode(.palette)
            .foregroundStyle(Color.white, selected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.black.opacity(0.35)))
            // The check draws itself in and out, as the system's own selection does.
            .contentTransition(.symbolEffect(.replace))
            .animation(.snappy, value: selected)
            .shadow(radius: 2)
    }
}

struct GridCell: View {
    let book: Book
    let selected: Bool
    let selecting: Bool
    /// True while this book is in flight to or from the reader; its place on the shelf stays empty.
    var coverHidden = false
    /// Another book on the shelf has the same title and author, and no series sets the two apart.
    var lookAlike = false
    /// Where the cover is matched with the list's, so switching the view moves it.
    var coverSpace: Namespace.ID?
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    /// Where the cover's lookup found the book; `whereabouts` is not observed, so the label reads this.
    @State private var lookedUp: BookWhereabouts?

    var body: some View {
        let caption = book.author
        // The series and the book's number in it, or for a look-alike its size: two volumes never look the same.
        let detail = book.seriesLine ?? (lookAlike ? book.sizeLine : nil)
        VStack(alignment: .leading, spacing: 9) {
            CoverView(book: book, onLookedUp: { lookedUp = $0 })
                .matchedCover(book.id, in: coverSpace)
                .opacity(coverHidden ? 0 : 1)
                // The book leaves and returns in one frame; only its flight is animated.
                .animation(nil, value: coverHidden)
                // The marks come and go at once, as before, never faded with the spring that ends Select mode.
                .overlay(alignment: .bottomLeading) {
                    if selecting { SelectionMark(selected: selected).padding(10).transition(.identity) }
                }
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 7).stroke(.tint, lineWidth: 3).padding(-4).transition(.identity)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title).font(.system(.subheadline, design: book.titleDesign).weight(.medium)).lineLimit(2)
                if let detail { Text(detail).font(.caption).foregroundStyle(Palette.ink2).lineLimit(1) }
                let progress = sync?.progress(of: book) ?? book.progress
                // A named figure ("Furthest 15%", after going back) takes a line of its own, so the author stays whole.
                let named = ReadPercent.furthestDiffers(furthest: progress, current: book.progress)
                HStack(spacing: 4) {
                    Text(caption.isEmpty ? " " : caption).lineLimit(1)
                    Spacer(minLength: 4)
                    if !named { Text(ReadPercent.text(progress)).monospacedDigit() }
                }
                .font(.caption).foregroundStyle(Palette.ink2)
                if named {
                    Text(book.shelfPercent(furthest: progress)).monospacedDigit().lineLimit(1)
                        .font(.caption).foregroundStyle(Palette.ink2)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([book.title, book.author, detail ?? "", book.status.label,
                             book.shelfPercent(furthest: sync?.progress(of: book) ?? book.progress),
                             sync?.notDownloaded.contains(book.id) == true
                                 ? sync?.coverSign(of: book, found: lookedUp)?.meaning ?? String(localized: "Not downloaded") : ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ListRow: View {
    let book: Book
    let selected: Bool
    let selecting: Bool
    /// Another book on the shelf has the same title and author, and no series sets the two apart.
    var lookAlike = false
    /// Where the cover is matched with the grid's, so switching the view moves it.
    var coverSpace: Namespace.ID?
    @Environment(AppSettings.self) private var settings
    @Environment(SyncCenter.self) private var sync: SyncCenter?

    /// The furthest place any device reached.
    private var progress: Double { sync?.progress(of: book) ?? book.progress }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(wide: true)
            row(wide: false)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(selected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// "Author · Series, book 3", either one alone, or the chapter count when the book has neither; a look-alike
    /// adds its chapter count.
    private var subtitle: String {
        let parts = [book.author, book.seriesLine ?? ""].filter { !$0.isEmpty }
        guard parts.isEmpty else { return (parts + (lookAlike && book.seriesLine == nil ? [book.sizeLine] : [])).joined(separator: " · ") }
        return book.sizeLine
    }

    private func row(wide: Bool) -> some View {
        HStack(spacing: 14) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(Palette.ink3)).font(.title3)
                    .contentTransition(.symbolEffect(.replace))
                    .animation(.snappy, value: selected)
                    // At once, as before, never faded with the spring that ends Select mode.
                    .transition(.identity)
            }
            CoverView(book: book, showsText: false, showsRibbon: false).frame(width: 34)
                .matchedCover(book.id, in: coverSpace)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title).font(.system(.body, design: book.titleDesign).weight(.medium)).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(Palette.ink2).lineLimit(1)
            }
            .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            if wide {
                Text(book.lastRead.map { $0.formatted(.relative(presentation: .named)) } ?? "—")
                    .font(.caption).foregroundStyle(Palette.ink2).scaledFrame(width: 110, relativeTo: .caption, alignment: .leading)
                ProgressView(value: progress).progressViewStyle(.tracked).tint(book.status.color(accent: settings.accent.color)).scaledFrame(width: 120)
            }
            let percent = Text(book.shelfPercent(furthest: progress))
                .font(.subheadline).monospacedDigit().foregroundStyle(Palette.ink2)
            // The column of plain percents keeps its width; a named one ("Furthest 3%") takes what it needs.
            if ReadPercent.furthestDiffers(furthest: progress, current: book.progress) {
                percent.fixedSize()
            } else {
                percent.scaledFrame(width: 46, relativeTo: .subheadline, alignment: .trailing)
            }
            Circle().fill(book.status.color(accent: settings.accent.color)).frame(width: 9, height: 9)
        }
    }
}

private extension View {
    /// One cover in the grid and the list alike, when a space is given.
    @ViewBuilder
    func matchedCover(_ id: Book.ID, in space: Namespace.ID?) -> some View {
        if let space { matchedGeometryEffect(id: id, in: space) } else { self }
    }
}

extension ShelfSort {
    /// The order in the words the Sort menu uses.
    var label: String {
        switch self {
        case .recent: String(localized: "Last read")
        case .added: String(localized: "Date added")
        case .title: String(localized: "Title")
        case .author: String(localized: "Author")
        case .series: String(localized: "Series")
        case .progress: String(localized: "Progress")
        }
    }
}

/// Books of one series in a row on the shelf, or the books in none.
struct ShelfRun: Identifiable {
    let id: Int
    let series: String?
    let books: [Book]
}

/// Memoizes the shelf's filtered/sorted books and series runs across view body passes where neither `books`,
/// `query`, nor the held order changed (for example while dragging the cover width slider).
private final class ShelfMemo {
    /// `shown` holds the percents the covers show, only while the shelf is sorted by them.
    private var key: (books: [Book], query: ShelfQuery, frozen: [Book.ID]?, shown: [Double]?)?
    private var visible: [Book] = []
    /// The ids of the books in `visible`, in order.
    private(set) var ids: [Book.ID] = []
    private var runs: [ShelfRun]?
    private var likeKey: [Book]?
    private var likes: Set<Book.ID> = []

    func lookAlikes(_ books: [Book]) -> Set<Book.ID> {
        if likeKey != books {
            likes = Book.lookAlikes(books)
            likeKey = books
        }
        return likes
    }

    func resolve(books: [Book], query: ShelfQuery, hold: ShelfOrderHold, bySeries: Bool,
                 progress: (Book) -> Double) -> (visible: [Book], runs: [ShelfRun]) {
        let shown = query.sort == .progress ? books.map(progress) : nil
        if key?.books != books || key?.query != query || key?.frozen != hold.order || key?.shown != shown {
            visible = hold.arrange(query.apply(to: books, progress: progress))
            ids = visible.map(\.id)
            key = (books, query, hold.order, shown)
            runs = nil
        }
        if bySeries {
            if let runs { return (visible, runs) }
            let grouped = ShelfQuery.seriesGroups(visible).enumerated().map {
                ShelfRun(id: $0.offset, series: $0.element.series, books: $0.element.books)
            }
            runs = grouped
            return (visible, grouped)
        }
        return (visible, [])
    }
}

/// "Remove N books from the library?", asked where the Remove was chosen.
private struct RemoveBooksQuestion: ViewModifier {
    let count: Int
    @Binding var isPresented: Bool
    let remove: () -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Remove \(count) books from the library?", isPresented: $isPresented, titleVisibility: .visible) {
                Button("Remove", role: .destructive, action: remove)
            } message: {
                Text("They go to Recently Deleted on every device and can be restored from there. The original files you added them from are not deleted.")
            }
    }
}

/// The heading over a run of one series: its name and how many of its books are shown.
struct SeriesHeading: View {
    let run: ShelfRun

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(run.series ?? String(localized: "Not in a series")).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text("\(run.books.count)").font(.subheadline).monospacedDigit()
        }
        .foregroundStyle(Palette.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// How much of the shelf's bar fits, from everything to only Import and "More". A button that has no room
/// leaves into "More", always in this order: the size slider, the look, then sort; the search field shrinks to an icon;
/// the view switch becomes one button, then leaves too; Select leaves last. Import always stays.
enum ShelfBarFit: Int, CaseIterable, Comparable {
    case everything, noSlider, noLook, noSort, searchIcon, viewButton, noView, noSelect

    static func < (a: ShelfBarFit, b: ShelfBarFit) -> Bool { a.rawValue < b.rawValue }

    /// The fullest bar that fits a shelf this wide. `more`: "More" stays on the bar even with everything else
    /// there, for what only it offers.
    static func fitting(width: CGFloat, searchInBar: Bool, more: Bool = false, sync: Bool = false) -> ShelfBarFit {
        allCases.first { $0.width(searchInBar: searchInBar, more: more, sync: sync) <= width } ?? .noSelect
    }

    /// Room the bar takes at this fit, with some to spare, so nothing is cut or wraps.
    func width(searchInBar: Bool, more: Bool = false, sync: Bool = false) -> CGFloat {
        #if os(iOS) || os(visionOS)
        // Side margins and room for the title when it moves into the bar.
        let (other, button, slider, segments, search): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = (140, 46, 216, 100, 260)
        #else
        // The window buttons, the title and the margins. The Mac's search field folds into an icon by itself
        // when the bar runs out of room, so from `searchIcon` on it is counted as one.
        let (other, button, slider, segments, search): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = (210, 42, 210, 84, 220)
        #endif
        var total = other + button  // Import
        if self > .everything || more { total += button }  // More
        if sync { total += button }  // Sync, always on the bar
        if self < .noSlider { total += slider }
        if self < .noLook { total += button }
        if self < .noSort { total += button }
        if searchInBar { total += self < .searchIcon ? search : button }
        if self < .viewButton { total += segments } else if self < .noView { total += button }
        if self < .noSelect { total += button }
        #if os(iOS) || os(visionOS)
        if self == .everything { total += button }  // Settings, which goes into "More" with the first item to leave
        #endif
        return total
    }
}

/// What the shelf's sync line says: that sync is off, or what went wrong.
struct SyncNote: Equatable {
    var text: String
    var off: Bool
}

/// What a book on the shelf answers to besides its tap: a long press or a right click chooses it in Select mode
/// (on Apple TV a long press opens the book's menu), and VoiceOver offers the book's actions. The button's own press
/// feedback stays as it is.
private struct BookPress<Actions: View, BookMenu: View>: ViewModifier {
    let hold: () -> Void
    let rightClick: () -> Void
    @ViewBuilder let actions: () -> Actions
    /// Apple TV's menu of the book.
    @ViewBuilder let menu: () -> BookMenu

    func body(content: Content) -> some View {
        content
            #if os(tvOS)
            // Apple TV: a long press of select opens the book's menu out of its lifted cover, as the system's own
            // grids do (`menu`); Select mode is one of its choices.
            .contextMenu { menu() }
            #else
            // Alongside the button's tap, so the press still shows and a short tap still opens the book.
            .simultaneousGesture(LongPressGesture().onEnded { _ in hold() })
            #endif
            #if !os(visionOS) && !os(tvOS)
            .gesture(SecondaryClick(action: rightClick))
            #endif
            .accessibilityIdentifier("shelf.book")
            .accessibilityActions { actions() }
    }
}

#if os(iOS)
/// A right click (a secondary click of a pointer) on an iPad or an iPhone with a mouse or a trackpad.
private struct SecondaryClick: UIGestureRecognizerRepresentable {
    let action: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.buttonMaskRequired = .secondary
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended { action() }
    }
}
#elseif os(macOS)
/// A right click on the Mac.
private struct SecondaryClick: NSGestureRecognizerRepresentable {
    let action: () -> Void

    func makeNSGestureRecognizer(context: Context) -> NSClickGestureRecognizer {
        let recognizer = NSClickGestureRecognizer()
        // The right mouse button.
        recognizer.buttonMask = 0x2
        return recognizer
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSClickGestureRecognizer, context: Context) {
        if recognizer.state == .ended { action() }
    }
}
#endif

#if os(tvOS)
/// The buttons of Apple TV's shelf bar that open a card of choices.
enum TVBarChoices: String, Identifiable {
    case look, sort, more
    var id: String { rawValue }

    var title: String {
        switch self {
        case .look: String(localized: "App look")
        case .sort: String(localized: "Sort by")
        case .more: String(localized: "More")
        }
    }
}

/// The shelf of covers on a television, read from across the room. The covers take the whole width of the shelf
/// between them, so they grow with the screen; the size chosen in the shelf's menu sets how many share a row: four
/// large covers, five medium ones, six small ones.
enum TVShelf {
    /// The width a row's worth of covers spans in the units of the shelf's size setting: the size it is set to
    /// divides it into the covers of a row.
    private static let rowInSizeUnits = 640.0

    static func columns(coverWidth: Double) -> Int {
        min(max(Int((rowInSizeUnits / max(coverWidth, 1)).rounded()), 3), 7)
    }

    /// The space between covers, a fortieth of the shelf: room for a focused cover to lift clear of its neighbours.
    static func gap(shelf width: CGFloat) -> CGFloat {
        max(width / 40, 24)
    }
}
#endif
