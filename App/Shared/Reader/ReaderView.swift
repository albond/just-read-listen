import Library
import ReaderCore
import ReaderLayout
import SwiftUI
#if os(macOS)
import IOKit.ps
#endif

/// The reading screen. A tap shows the controls, reading hides them; the status line always stays.
struct ReaderView: View {
    let bookID: Book.ID
    /// The book already opened by the shelf while the cover was turning, so the text is there at once.
    var prepared: ReaderModel?
    /// Returns to the shelf with the closing-book animation.
    let close: () -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(AppSettings.self) private var settings
    /// Nil where the app keeps no statistics.
    @Environment(ReadingStats.self) private var stats: ReadingStats?
    /// Nil where nothing is synced (previews).
    @Environment(SyncCenter.self) private var sync: SyncCenter?
    /// Why the book's files could not be downloaded; the page says so instead of the text.
    @State private var fetchProblem: String?
    /// True while this reader has told the sync its book is open; each appearance counts once.
    @State private var holdsBook = false
    @State private var model: ReaderModel?
    @Environment(\.openURL) private var openURL
    /// The size of the ring while the book's files download, following the text size.
    @ScaledMetric(relativeTo: .largeTitle) private var downloadRing: CGFloat = 64
    /// The pages on screen, for a book of fixed pages (PDF, DjVu, a comic); nil for a book of text.
    @State private var pager: PageReaderModel?
    @State private var chrome = true
    /// The sheets of the reader grow out of the control that opened them (`zoomSource`).
    @Namespace private var sheets
    #if os(tvOS)
    private enum TVControl: Hashable {
        case library, details, action(ReaderAction), more
    }
    @FocusState private var tvFocus: TVControl?
    @State private var lastTVControl: TVControl?
    /// The shelf shows a card, a question or the choice of where to continue over the book (`ShelfView.overReader`).
    @Environment(\.overReader) private var overReader
    #endif
    /// A finger has touched the window since the book opened: the controls greeting the reader no longer step
    /// aside by themselves, since a menu may just have been opened from them.
    @State private var touchedSinceOpen = false
    @State private var showContents = false
    /// The strip kept clear at the top of this window (status bar, sensor housing), measured from the window itself.
    @State private var topInset = LayoutMemory.shared.frontTopInset
    #if os(tvOS)
    /// The TV's own margin at the top of the screen: the window's safe area, which the navigation bar never adds to.
    @State private var screenTop = Self.windowTop
    #endif
    /// The room the side column of a shut foldable takes over the text where the system keeps no strip for it.
    @State private var railClear: CGFloat = 0
    /// Where the side column of a shut foldable stands, in the window's coordinates (`SideRail.column`).
    @State private var railFrame: CGRect = .zero
    /// The foot of the reader's top bar in the window, as it stands while shown (`BackButtonProbe`).
    @State private var barFoot: CGFloat = 0
    @State private var showText = false
    @State private var showEditor = false
    @State private var showNotes = false
    @State private var showSearch = false
    @State private var showListen = false
    @State private var showReplace = false
    /// The theme, reading-mode and More panels: popovers hanging from their buttons on every device.
    @State private var showTheme = false
    @State private var showMode = false
    @State private var showMore = false
    #if os(tvOS)
    @State private var showMoreTheme = false
    @FocusState private var moreThemeFocused: Bool
    #endif
    /// On the Mac a reader panel hangs from its button in the row along the bottom (true) or in the window's
    /// toolbar (false): the bar it was opened from.
    @State private var panelsInRow = false
    /// The highlight whose note is being written.
    @State private var noteFor: Highlight?
    @Environment(\.scenePhase) private var scenePhase
    /// Nil only in previews; the app always puts it here.
    @Environment(AppLock.self) private var lock: AppLock?
    #if os(macOS)
    /// False while another window or another app has the focus.
    @Environment(\.appearsActive) private var appearsActive
    #endif
    /// The auto-scroll speed the lock paused, to go on with once it opens.
    @State private var speedBeforeLock = 0
    @State private var onCover = false
    /// The target of "‹" (from the window's top to its foot, out to the window's edge on its side) and the row along
    /// the bottom, in the window's coordinates, as they stand while shown: while they are away, a tap there goes
    /// back (‹) or brings the controls back, never moves the text.
    @State private var backFrame: CGRect = .zero
    @State private var rowFrame: CGRect = .zero
    /// The radius of the screen's corners, which sets how far the row along the bottom keeps from its sides.
    @State private var screenCorner: CGFloat = 0
    /// Pages or scroll is asked over the text: no mode was ever chosen (`AppSettings.asksReadingMode`).
    @State private var askMode = false
    /// The reader was told the book was removed on another device.
    @State private var removalSeen = false
    @State private var showCard = false
    /// Where to tap, shown once on a touch screen until the reader closes it (and again after the settings are reset).
    @State private var tapHint = false
    /// Width of the reading window, rounded; the title is measured again when it changes (a foldable opening).
    @State private var windowWidth = 0
    /// Size of the reading window, rounded: with the fold it decides where the controls go.
    @State private var windowSize: CGSize = .zero
    /// The size of the reading area, which decides the situation whose margins and columns apply.
    @State private var readingArea: CGSize = .zero
    /// This window's own geometry: its situation, its committed reading area and whether a resize is settling.
    @State private var geometry = WindowGeometry()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The reader moved to another device's place: the short note that says so, with the way back.
    @State private var continued: ContinuedNote?
    /// How a book whose file is not here opens, once the download could not start.
    @State private var route: OpenRoute.Step?
    /// "Last seen on iPhone, 12 Oct.", for a book no device holds.
    @State private var lastSeen: String?
    /// A try to download and open the book runs.
    @State private var retrying = false
    /// The download got nothing for 10 s and another device is asked as well: what it is doing about it.
    @State private var stallLine: String?
    /// Whether a book was read here before this one opened (any book with a place): such a reader keeps the mode
    /// they read in and is not asked. Taken when the reader appears, so an open after a download asks the same.
    @State private var readBeforeOpening = true

    private var showsModeQuestion: Bool {
        askMode && !onCover && pager == nil && model?.content != nil
    }

    // The body is cut into a few chained parts so the compiler can check each in reasonable time.

    /// The page with the side panel of contents over it, and the sheets and alerts of the reader.
    private var framed: some View {
        GeometryReader { proxy in
            let _ = updateWidth(proxy.size)
            // The panel floats over the page and never narrows it, so the text is not laid out again for it.
            page
                .environment(\.readerPanelOpen, showContents)
                .environment(\.readerControls, controls)
                .focusedSceneValue(\.readerCommands, commands)
                #if os(iOS)
                // "‹" works while the controls are away: a tap where it stands goes back to the shelf, rather than
                // reaching the text under it. The Mac keeps its toolbar; a shut foldable has its bars on the
                // right edge; visionOS hangs "‹" in an ornament outside the window, never over the text.
                .overlay(alignment: .topLeading) {
                    if !chrome, controls == .bottom, model?.content != nil, !onCover, !listenLocked {
                        HiddenBackButton(back: backFrame, close: close)
                    }
                }
                .environment(\.readerHiddenBars, hiddenBars)
                #endif
                #if os(tvOS)
                .overlay {
                    if chrome, !showContents, !showsModeQuestion, !overReader, continued == nil, !listenLocked {
                        tvControls
                    }
                }
                #endif
                .overlay {
                    if let model {
                        ReaderSidePanel(isOpen: $showContents, model: model, pager: pager)
                            .tint(settings.accent.tint)
                    }
                }
                .overlay {
                    // Pages or scroll, asked once over the first book opened; the hint where to tap waits for it.
                    if showsModeQuestion {
                        ModeQuestion { mode in
                            geometry.choose(mode, in: settings)
                            // The tap that answered is not a reason to skip the hint where to tap.
                            touchedSinceOpen = false
                            askMode = false
                        }
                        .tint(settings.accent.tint)
                        .transition(.opacity)
                    }
                }
                .overlay {
                    if tapHint, pager == nil {
                        TapZoneHint(zones: settings.tapZones) { tapHint = false }
                    }
                }
                #if os(iOS) || os(visionOS)
                .task(id: "\(model != nil)|\(onCover)|\(askMode)") {
                    // The first book opened on a touch screen shows where to tap, once the text is there: never
                    // over the cover, where it took the first tap meant for "Start reading", and not before
                    // the reading mode is chosen.
                    guard model != nil, !onCover, !askMode, !UITestMode.isOn, !UserDefaults.standard.bool(forKey: TapZoneHint.seenKey) else { return }
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled, !touchedSinceOpen, !sheetShown else { return }
                    // The page alone under the hint, as it is read: the controls step aside.
                    chrome = false
                    tapHint = true
                }
                #endif
        }
        // The bars float over the text as glass: the text never keeps room for them, so showing them moves nothing.
        .environment(\.readerTopInset, topInset)
        .environment(\.windowGeometry, geometry)
        // Each window settles its own geometry; the one in front names its situation for the settings edited per
        // situation (margins, columns), so a sheet opened here edits this window's.
        .onAppear { geometry.setActive(scenePhase != .background) }
        .onChange(of: geometry.key) { if isFrontWindow { adoptSituation() } }
        .onChange(of: scenePhase) { _, phase in
            geometry.setActive(phase != .background)
            if isFrontWindow { adoptSituation() }
        }
        .onChange(of: twoFit) { if isFrontWindow { adoptSituation() } }
        // While the Text settings are open here, this window's situation is the one they edit: another window
        // settling meanwhile (two iPad windows are both active) leaves it alone.
        .onChange(of: showText) { _, open in
            if open {
                WindowGeometry.editing = geometry
            } else if WindowGeometry.editing === geometry {
                WindowGeometry.editing = nil
            }
        }
        .onDisappear { if WindowGeometry.editing === geometry { WindowGeometry.editing = nil } }
        #if os(macOS)
        .onChange(of: appearsActive) { if isFrontWindow { adoptSituation() } }
        #endif
        #if os(iOS) || os(visionOS)
        .background {
            TopInsetProbe(inset: $topInset).ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
        }
        .background {
            FirstTouchWatcher { touchedSinceOpen = true }.allowsHitTesting(false).accessibilityHidden(true)
        }
        #endif
        #if os(iOS)
        .background {
            BackButtonProbe(shown: chrome, findsBack: controls == .bottom,
                            foot: { y in if abs(y - barFoot) > 0.5 { barFoot = y } }) { frame in
                if frame != backFrame { backFrame = frame }
            }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        #endif
        .background {
            ScreenCornerProbe(radius: $screenCorner).allowsHitTesting(false).accessibilityHidden(true)
        }
        .background(settings.readerTheme.paper.ignoresSafeArea())
        // Search, Contents, the bookmark and every other action have their shortcuts in the menu bar
        // (`ReaderMenu`), as Settings › Keys sets them.
        .navigationTitle(store.book(bookID)?.numberedTitle ?? "")
        #if os(iOS) || os(visionOS)
        .navigationBarTitleDisplayMode(.inline)
        #if os(visionOS)
        .toolbar(.hidden, for: .navigationBar)
        #else
        .toolbar(chrome ? .visible : .hidden, for: .navigationBar)
        #endif
        .statusBarHidden(!chrome)
        #elseif os(tvOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .navigationBarBackButtonHidden(true)
        #if os(iOS) || os(visionOS)
        // The column of system bars on a shut foldable has no More menu of ours: there the settings come up as a sheet.
        .sheet(isPresented: Binding(get: { showText && textAsSheet }, set: { showText = $0 })) {
            textSheet.zoomed(from: sheetZoom(.text).source, in: sheetZoom(.text).namespace)
        }
        .toolbarVisibility(chrome && controls == .side ? .visible : .hidden, for: .bottomBar)
        #endif
        .sheet(isPresented: $showEditor) {
            // "Edit toolbar…" is in More.
            ToolbarEditor(content: capabilities).environment(settings).tint(settings.accent.tint).hiddenUnderLock().sheetWidth()
                .zoomed(from: ReaderSheetSource.more, in: chrome ? sheets : nil)
        }
        .sheet(isPresented: $showNotes) {
            if let model {
                NotesSheet(model: model).environment(settings).tint(settings.accent.tint).hiddenUnderLock().sheetWidth()
                    .zoomed(from: sheetZoom(.bookmarks).source, in: sheetZoom(.bookmarks).namespace)
            }
        }
        #if os(tvOS)
        // The panels that hang from the row's buttons elsewhere.
        .sheet(isPresented: $showTheme) { themePanel }
        .sheet(isPresented: $showText) { textSheet }
        .sheet(isPresented: $showMode) { modePanel }
        .sheet(isPresented: $showMore, onDismiss: { showMoreTheme = false }) { tvMorePanel }
        .onChange(of: chrome) { _, shown in
            if !shown { lastTVControl = nil }
        }
        #endif
        #if os(iOS) || os(visionOS) || os(tvOS)
        .sheet(isPresented: $showSearch) {
            searchPanel.zoomed(from: sheetZoom(.search).source, in: sheetZoom(.search).namespace)
        }
        .sheet(isPresented: $showListen, onDismiss: { model?.narrator.dismissProblem() }) {
            listenPanel.zoomed(from: sheetZoom(.listen).source, in: sheetZoom(.listen).namespace)
        }
        #else
        // On the Mac Search and Listen are popovers hanging from their buttons (`control(for:inRow:)`, `moreMenu`).
        .onChange(of: showListen) { _, shown in if !shown { model?.narrator.dismissProblem() } }
        #endif
        // A service or a model that could not make the speech stops the reading, or hands it to the Apple voice
        // when that is the fallback; the reason is shown here unless the Listen sheet, which shows it too, is open.
        .alert(model?.narrator.speaking == true ? Text("Reading on with the Apple voice") : Text("Reading aloud stopped"),
               // However the alert goes away, the problem goes with it: a binding left true would hold the alert
               // as shown while none is, and nothing else would be presented until the app was sent away.
               isPresented: Binding(get: { model?.narrator.problem != nil && !showListen },
                                    set: { if !$0, !showListen { model?.narrator.dismissProblem() } })) {
            Button("Voice settings") { perform(ReaderAction.listen) }
            Button("OK", role: .cancel) { model?.narrator.dismissProblem() }
        } message: {
            Text(model?.narrator.problem ?? "")
        }
        // Removed on another device while open here: the book stays until it is closed, then goes to Recently Deleted.
        .alert("Removed on another device", isPresented: Binding(get: { removedElsewhere && !removalSeen },
                                                                 set: { if !$0 { removalSeen = true } })) {
            Button("Keep Reading", role: .cancel) { removalSeen = true }
            Button("Close") {
                removalSeen = true
                close()
            }
        } message: {
            Text("This book goes to Recently Deleted when you close it, and can be restored from there.")
        }
        .sheet(isPresented: $showReplace) {
            if let model {
                ReplaceSheet(model: model).environment(settings).tint(settings.accent.tint).hiddenUnderLock().sheetWidth()
                    .zoomed(from: sheetZoom(.replace).source, in: sheetZoom(.replace).namespace)
            }
        }
        .sheet(item: $noteFor) { mark in
            NoteEditor(note: mark.note) { text in model?.update(mark.id) { $0.note = text } }
                .tint(settings.accent.tint)
                .hiddenUnderLock().sheetWidth()
                // Out of the strip's note button.
                .zoomed(from: ReaderSheetSource.note, in: sheets)
        }
        .sheet(isPresented: $showCard) {
            BookCard(bookID: bookID, removed: close)
                .environment(store)
                .environment(settings)
                .hiddenUnderLock().sheetWidth()
        }
        // A note of the book opened from its mark.
        .sheet(item: Binding(get: { model?.shownNote }, set: { model?.shownNote = $0 })) { note in
            if let model {
                NoteSheet(note: note, model: model).tint(settings.accent.tint).hiddenUnderLock().sheetWidth()
            }
        }
        // An address outside the book opens only once the reader says so; Apple TV shows where it leads.
        .confirmationDialog(Text(verbatim: model?.pendingLink?.host() ?? model?.pendingLink?.absoluteString ?? ""),
                            isPresented: Binding(get: { model?.pendingLink != nil }, set: { if !$0 { model?.pendingLink = nil } }),
                            titleVisibility: .visible, presenting: model?.pendingLink) { url in
            #if !os(tvOS)
            Button("Open") {
                model?.pendingLink = nil
                openURL(url)
            }
            #endif
            Button("Cancel", role: .cancel) { model?.pendingLink = nil }
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }

    /// The reader with its toolbar, opening and closing the book, and what other devices do meanwhile.
    private var reading: some View {
        Group {
            // Where the bar can rank its items (iOS 27, macOS 27), it keeps the important ones when it is short
            // of room; before that every item stays and the bar is laid out as it always was. visionOS does not rank.
            #if os(visionOS)
            // visionOS hangs the bar and the row in ornaments outside the window, so they never lie over the text.
            // A strip (the voice, a highlight, auto-scroll, search) takes the row's place under the window, as it
            // takes the row's place along the bottom elsewhere.
            framed.modifier(VisionOrnaments(chrome: chrome, showsRow: showsRow && textShown, showsStrip: stripShown) {
                topOrnament
            } row: {
                bottomBar
            } strip: {
                if let model, textShown { strips(model) }
            })
            #elseif os(tvOS)
            framed
                .modifier(RemoteControl(move: remoteMove, select: showTVControls, back: remoteBack, textBare: textBare))
                .background { TVPlaybackRemote(playPause: { run(.listen) }) }
                .onAppear { screenTop = Self.windowTop }
            #else
            if #available(iOS 27.0, macOS 27.0, *) {
                framed.toolbar { rankedToolbar }
            } else {
                framed.toolbar { toolbar }
            }
            #endif
        }
        // The reader's colour scheme is set by the shelf it is pushed from, so nothing outside overrides it.
        .animation(.easeInOut(duration: 0.2), value: chrome)
        .task {
            if !holdsBook {
                sync?.opened(bookID)
                holdsBook = true
            }
            guard model == nil else {
                // Back after leaving during the download: it goes on; otherwise the clock does.
                if model?.content == nil, fetchProblem == nil, sync?.downloads[bookID] == nil { retryDownload() } else if model?.content != nil { startClock(model) }
                return
            }
            let created = prepared ?? ReaderModel(bookID: bookID, store: store)
            let id = bookID
            weak let center = sync
            created.placeSaved = { jump, confirmed in center?.placeSaved(id, jump: jump, confirmedManualRead: confirmed) }
            // The page rested: the place goes to the other devices while the book stays open.
            created.placeRested = { center?.readingStopped(id) }
            // The reading rule of "Continue from another device": what is shown, when reading resumes, the voice.
            created.placeShown = { place, how in center?.placeShown(id, place, voice: how.voice, image: how.image, jump: how.jump) }
            created.readingResumed = { center?.readingBegan(id) }
            created.voiceTouched = { center?.voiceTouched(id) }
            created.playbackBegan = { center?.voiceBegan(id) }
            created.playbackStopped = { bySleep in center?.voiceStopped(id, bySleep: bySleep) }
            created.restInterval = StandMode.placeWait(settings.placePause)
            // A book of pages opens at its first page; its cover is that page. A book opened at a place (a find, another
            // device's place) shows that place, also when the shelf already opened it while the cover turned.
            onCover = store.book(bookID)?.position == nil && !created.opensAtStartPlace && store.book(bookID)?.isPaged != true
            readBeforeOpening = store.books.contains { $0.position != nil }
            created.readerVisible = scenePhase != .background
            model = created
            MediaKeys.shared.attach(created, settings: settings)
            // A book synced from another device gets its files first; reading starts once they are here.
            guard await filesReady() else { return }
            await finishOpening(created)
        }
        #if os(iOS) || os(visionOS)
        .onAppear { RotationLock.apply(locked: settings.rotationLocked) }
        #endif
        .onDisappear {
            model?.clock?.stop()
            model?.clock = nil
            model?.save(.stop)
            model?.stopRestTimer()
            // Closing the book ends the reading aloud and auto-scroll; leaving the app does not.
            model?.narrator.stop()
            if let model { MediaKeys.shared.detach(model) }
            model?.autoSpeed = 0
            // The page index goes on to other books.
            LineIndex.shared.closed(bookID, model: model)
            // Closed: its place goes out now.
            if holdsBook {
                sync?.closed(bookID)
                holdsBook = false
            }
            #if os(iOS) || os(visionOS)
            // The shelf turns with the device whatever the reader chose for reading.
            RotationLock.apply(locked: false)
            #endif
        }
        // Leaving the app may be the last chance: the system can end it without another word.
        .onChange(of: scenePhase) { _, phase in
            // Coming back is not reading: the place another device left may be taken first.
            model?.readerVisible = phase != .background
            if phase == .active {
                model?.narrator.refreshHighlight()
                model?.restartReading()
            } else {
                model?.save(.stop)
            }
            updateClock()
        }
        // The screen locked or the Mac went to sleep, and Handoff of the book on screen.
        .modifier(ReaderStopsAndHandoff(bookID: bookID, model: model, sync: sync,
                                        handoff: sync?.isOn == true && !settings.lockEnabled && !StandMode.isOn, updateClock: updateClock))
        .overlay(alignment: .top) {
            if let continued {
                ContinuedBanner(note: continued) {
                    self.continued = nil
                    Task { await model?.go(to: continued.back) }
                } dismiss: { self.continued = nil }
                .padding(.top, 8)
            }
        }
        .animation(.easeOut(duration: 0.25), value: continued)
        .task(id: continued) {
            guard continued != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { continued = nil }
        }
    }

    /// Another device removed the book while it is open here (`SyncEngine.removedWhileOpen`).
    private var removedElsewhere: Bool { sync?.engine.removedWhileOpen.contains(bookID) == true }

    /// The reading screen as it follows the voice, kept apart from `body` so the compiler can check each in time.
    private var followingVoice: some View {
        reading
        // The voice started, from here or from anywhere else (the watch, headphones, a widget, another device): its
        // player comes up in place of the controls, over the text rather than the cover, and not under a picked
        // highlight's strip. Observed here, above the cover and the text, so it is seen whichever is shown.
        .onChange(of: model?.playerCalls ?? 0) { showPlayer() }
        // The lock on the voice's strip opens when the reading ends, however it ended.
        .onChange(of: model?.narrator.speaking ?? false) { _, speaking in
            if !speaking { model?.voiceEnded() }
        }
        #if DEBUG
        // "-uiTestPlayAfter <seconds>": after that pause Play reaches the reader from outside it, the way headphones,
        // the lock screen, a widget and the watch's Play reach it, whatever the reader shows meanwhile.
        .task { await playFromOutsideIfAsked() }
        #endif
    }

    var body: some View {
        followingVoice
        // Under the lock the text stands still and no reading is counted; it goes on once the lock opens.
        .onChange(of: lock?.locked ?? false) { _, locked in
            if locked {
                if let model, model.autoSpeed > 0 {
                    speedBeforeLock = model.autoSpeed
                    model.autoSpeed = 0
                }
            } else {
                if speedBeforeLock > 0, let model, model.autoSpeed == 0, !model.narrator.speaking { model.autoSpeed = speedBeforeLock }
                speedBeforeLock = 0
            }
            updateClock()
        }
        #if os(macOS)
        // On the Mac a window stays active while another app or another window is in front.
        .onChange(of: appearsActive) { _, active in
            if !active { model?.save(.stop) }
            // The reader in front answers the media keys.
            if active, let model { MediaKeys.shared.attach(model, settings: settings) }
            updateClock()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model?.save(.stop)
            updateClock()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model?.restartReading()
            updateClock()
        }
        // Quitting does not close the windows, so the book is put away here.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model?.clock?.stop()
            model?.save(.stop)
        }
        #endif
        // Showing or hiding the controls is a tap on the page.
        .onChange(of: chrome) { _, _ in model?.clock?.ping() }
        .onChange(of: settings.placePause) { _, pause in model?.restInterval = StandMode.placeWait(pause) }
        // The card can cut the contents again or split a file off; the place it keeps is the one on screen now.
        .onChange(of: showCard) { _, shown in if shown { model?.save(.stop) } }
        // A book of pages opened again with other files, in another order or with other pages left out, gets new
        // pages; every opening of the content gives a new load token.
        .onChange(of: model?.chapters.count) { updatePager() }
        .onChange(of: model?.loadToken) { updatePager() }
        .modifier(FollowsPageLayout(model: model))
        // Replacement rules that arrive by sync while the book is open apply at once, the place kept exactly;
        // rules changed here come the same way.
        .onChange(of: store.book(bookID)?.replacements) { _, _ in model?.rulesChanged() }
        #if DEBUG
        // For a test run: the place last saved, and a replacement rule put into the library as a sync would bring it.
        .overlay {
            if UITestMode.isOn, let model {
                Color.black.opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.place")
                    .accessibilityLabel(UITestMode.carried(model.savedForTests, in: "Saved place"))
                    .accessibilityValue(model.savedForTests)
                Color.black.opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.indexedWidth")
                    .accessibilityLabel(UITestMode.carried(model.indexedWidthForTests, in: "Indexed width"))
                    .accessibilityValue(model.indexedWidthForTests)
                // Chapters laid out from a stored line table, and lines shaped from one that failed their check.
                let index = "\(model.fromIndexForTests) \(model.indexCheckFailuresForTests)"
                Color.black.opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.fromIndex")
                    .accessibilityLabel(UITestMode.carried(index, in: "From the index"))
                    .accessibilityValue(index)
                #if os(iOS)
                if CommandLine.value(after: "-testPlaybackScript") != nil {
                    Color.black.opacity(0.001)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                        .accessibilityElement()
                        .accessibilityIdentifier("reader.remoteTrace")
                        .accessibilityLabel(Text(verbatim: "Remote playback test"))
                        .accessibilityValue(WatchBridge.shared.playbackTestTrace)
                    if scenePhase == .active, model.narrator.paused, let mark = model.narrator.currentMark {
                        Color.black.opacity(0.001)
                            .frame(width: 1, height: 1)
                            .allowsHitTesting(false)
                            .accessibilityElement()
                            .accessibilityIdentifier("reader.pausedMark")
                            .accessibilityLabel(Text(verbatim: "Paused speech highlight"))
                            .accessibilityValue(Text(verbatim: "\(mark.chapter):\(mark.block):\(mark.start):\(mark.end)"))
                    }
                }
                #endif
                // The book open in this reader.
                Color.black.opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.book")
                    .accessibilityLabel(UITestMode.carried(bookID.uuidString, in: "Open book"))
                    .accessibilityValue(bookID.uuidString)
                // The voices reading aloud anywhere in the app, not only in this reader.
                Color.black.opacity(0.001)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("reader.voices")
                    .accessibilityLabel(UITestMode.carried("\(UITestVoices.shared.speaking)", in: "Voices reading"))
                    .accessibilityValue("\(UITestVoices.shared.speaking)")
            }
        }
        .task {
            guard UITestMode.isOn, let delay = Double(CommandLine.value(after: "-uiTestSyncRuleAfter") ?? ""),
                  let find = CommandLine.value(after: "-uiTestSyncRuleFind"),
                  let replace = CommandLine.value(after: "-uiTestSyncRuleReplace") else { return }
            try? await Task.sleep(for: .seconds(delay))
            let rules = (store.book(bookID)?.replacements ?? []) + [TextReplacement(find: find, replace: replace, scope: .book)]
            store.setReplacements(rules, for: bookID)
        }
        // "-uiTestMergeAfter <seconds>": after that pause another device merges the open book into its keeper, as a
        // sync would tell it; the reader's way on from there is the app's own. The keeper itself is left as it is.
        .task {
            guard UITestMode.isOn, bookID != UITestMode.keeperID,
                  let delay = Double(CommandLine.value(after: "-uiTestMergeAfter") ?? "") else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            sync?.engine.mergeWhileOpenForTests(bookID, into: UITestMode.keeperID)
        }
        #endif
        // A sync can bring new files for the open book: they are downloaded first, then the book is read anew.
        .onChange(of: store.book(bookID)?.files) { _, _ in
            // Not open yet, its file awaited (from another device, a file chosen here): it opens now.
            if model?.content == nil, fetchProblem != nil { return retryDownload() }
            Task {
                guard await filesReady() else { return }
                await model?.filesChanged()
            }
        }
        .onChange(of: Features.shared.isOn(.statistics) && settings.keepStats) { _, enabled in
            if enabled {
                if model?.content != nil { startClock(model) }
            } else {
                model?.clock?.stop()
                model?.clock = nil
            }
        }
    }

    // MARK: Other devices

    /// Offer to return to this device’s position after opening at another device’s place.
    private func noteOpenedElsewhere(_ model: ReaderModel) async {
        guard let sync, let book = store.book(bookID), let place = await sync.currentPlace(of: book), !place.isThisDevice else { return }
        let all = await sync.places(of: book)
        // What the screen shows is known once the page is laid out.
        for _ in 0..<20 where !model.screenKnown { try? await Task.sleep(for: .milliseconds(50)) }
        guard let found = ContinuedFrom(current: place, places: all, shows: model.shows) else { return }
        continued = ContinuedNote(found, progress: model.progress, book: model.book)
        // The book opened at the other device's newer place: the paragraph shows where.
        model.liftParagraph(at: found.from.position)
    }

    /// The chapter of a place, by its title or its number; a title saved with the stored copy's name shows the book's.
    static func chapterName(_ position: ReadingPosition, in book: Book? = nil) -> String {
        let title = book?.shownChapterTitle(of: position) ?? position.chapterTitle
        return title.isEmpty ? String(localized: "Chapter \(position.chapter + 1)") : title
    }

    /// The place before the last search went to a find, while it is not on the screen.
    private var searchReturn: ReadingPosition? {
        guard let model, let place = model.search.returnPlace, !model.shows(place) else { return nil }
        return place
    }

    /// A place as the way back from a search names it: its chapter and first words.
    static func backLine(_ position: ReadingPosition, in book: Book? = nil) -> SearchStrip.Back {
        SearchStrip.Back(chapter: chapterName(position, in: book), words: ContinuedFrom.firstWords(of: position))
    }

    /// Ends the search and goes back to where the reader was before it (the search strip's way back).
    private func returnFromSearch() {
        guard let model, let place = model.search.returnPlace else { return }
        model.search.end()
        Task { await model.go(to: place) }
    }

    /// Opens the book once its files are here, and what follows the opening, the same after a first try and after
    /// a retried download: the clock, the content, the rules, the reading session, "Listen here", the mode prompt,
    /// the note of another device's place and the controls stepping aside.
    private func finishOpening(_ created: ReaderModel) async {
        // Another device's place taken (the offer to continue, Handoff), not a find of the shelf's search.
        let handedOff = created.opensAtStartPlace && !created.startIsJump
        startClock(created)
        await created.open()
        // Rules that arrived (a sync) while the shelf was opening the book, before this view held it, apply now.
        created.rulesChanged()
        #if DEBUG && os(iOS)
        WatchBridge.shared.startPlaybackScript(model: created, settings: settings)
        #endif
        // A reading session carries on or begins; a place taken from another device begins a new one.
        sync?.readingBegan(bookID, tookPlace: handedOff)
        // "Listen here": the voice goes on here from the place the other device's voice was at.
        if created.listenOnOpen, created.failure == nil {
            created.listenOnOpen = false
            if let place = created.openedAt {
                created.startListening(at: place, settings: settings)
            } else {
                created.startListeningFromScreen(settings: settings)
            }
        }
        updatePager()
        #if os(iOS) || os(macOS)
        // A book left in translation opens in translation.
        if pager == nil, created.failure == nil, let translation = created.textTranslation(settings: settings), translation.isOn {
            await translation.recheck()
        }
        #endif
        // A new reader who never chose pages or scroll is asked, once, over the first book of text; a test run
        // only with "-uiTestAskMode".
        let asks = UITestMode.isOn ? CommandLine.arguments.contains("-uiTestAskMode") : settings.asksReadingMode(readBefore: readBeforeOpening)
        if pager == nil, created.failure == nil, asks { askMode = true }
        // A book opened at a find of the shelf's search shows the find, not where another device reads.
        if !handedOff, !created.startIsJump { await noteOpenedElsewhere(created) }
        // The controls greet the reader, then step aside; a tap (a click on the Mac) in the middle of the page
        // brings them back. The Mac's window toolbar stays.
        #if os(macOS)
        // The Mac's stand-in for `FirstTouchWatcher`: a click or a key in the app while the controls greet.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated { touchedSinceOpen = true }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        #endif
        try? await Task.sleep(for: .seconds(UITestMode.isOn ? 0.3 : 2.5))
        // Not once the reader has touched anything: a menu opened from the controls (More, Theme, the mode)
        // shows no flag here, and hiding the controls under it would leave it without its button.
        // Nor over the cover: its "‹" is the way back to the shelf, and the bar going away moved "Start reading"
        // under the finger. "Start reading" puts them away itself.
        if !touchedSinceOpen, !sheetShown, !onCover, !askMode { chrome = false }
    }

    /// Downloads the files the book still lacks. False when they could not be fetched (or the reader left).
    private func filesReady() async -> Bool {
        guard let sync, let book = store.book(bookID), sync.needsFiles(book) else { return true }
        fetchProblem = nil
        stallLine = nil
        // No new bytes for 10 s and a device holds the book: it is asked too, while the download goes on.
        // Counted from the last bytes that came, so a transfer that stops part way is seen too, once per stall.
        let id = book.id
        let watch = Task { @MainActor in
            var seen = sync.downloads[id]?.fraction ?? 0
            var since = ContinuousClock.now
            var asked = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                let now = sync.downloads[id]?.fraction ?? 0
                if now != seen {
                    seen = now
                    since = .now
                    asked = false
                    continue
                }
                guard !asked, ContinuousClock.now - since >= .seconds(10), let book = store.book(id) else { continue }
                asked = true
                let found = await sync.route(for: book, downloading: true, stalled: true)
                if case .ask(let holder, _) = found.step { stallLine = SyncCenter.holderLine(holder) }
            }
        }
        defer { watch.cancel() }
        do {
            try await sync.download(book)
            return !Task.isCancelled
        } catch {
            guard !Task.isCancelled else { return false }
            if !sync.isOn {
                fetchProblem = String(localized: "This book's files are in the sync folder. Turn sync on in Settings to download them.")
            } else if let problem = sync.setupProblem {
                fetchProblem = problem
            } else if let error = error as? SyncError, error == .unreachable {
                fetchProblem = String(localized: "This book isn't on this device yet, and the sync folder can't be reached. Check the connection and try again.")
            } else {
                fetchProblem = sync.describe(error)
            }
            // Not in a store this device reaches: asked of a device that holds it, or nowhere known.
            await findRoute(book, sync)
            return false
        }
    }

    /// The route for a book whose download could not start: another device (the request is written), or nowhere.
    private func findRoute(_ book: Book, _ sync: SyncCenter) async {
        let found = await sync.route(for: book)
        switch found.step {
        case .ask, .nowhere:
            route = found.step
            lastSeen = SyncCenter.lastSeenLine(found.inputs.lastSeen)
        default:
            route = nil
        }
    }

    private func retryDownload() {
        // The file's arrival is told twice (the shelf's list of missing files, and the sync that brought it): one
        // try opens the book.
        guard !retrying else { return }
        retrying = true
        route = nil
        Task {
            defer { retrying = false }
            guard await filesReady(), let model else { return }
            // The files are here: what kept the book from opening is over.
            fetchProblem = nil
            stallLine = nil
            // The tap on Try Again was not a touch of the text: the controls step aside as after any open.
            touchedSinceOpen = false
            await finishOpening(model)
        }
    }

    /// Makes the page reader for a book of fixed pages once its content is open, and again when its files change.
    private func updatePager() {
        guard let model, let pages = model.content?.pageBook else {
            // The book is not all pages any more: its chapters are text again, measured by the text's own share.
            model?.withinPage = nil
            // The translation of the pages left starts nothing more: its queue and a recognition under way stop.
            pager?.stopWork()
            pager = nil
            return
        }
        if let pager, pager.pages.identity == pages.identity { return }
        pager?.stopWork()
        // The page reader starts at the reader model's place and how far down its page that is.
        pager = PageReaderModel(reader: model, pages: pages, store: store)
    }

    @ViewBuilder
    private var page: some View {
        if fetchProblem != nil, let step = route, let sync {
            MissingFileView(bookID: bookID, step: step, lastSeen: lastSeen, setUpHint: fetchProblem, arrived: { retryDownload() },
                            close: { close() })
                .foregroundStyle(settings.readerTheme.ink)
                // What the holder says changes with each sync (it woke, it waits for Wi-Fi): the route is looked at
                // again. The file came, or a store this device reaches holds it now: the book downloads and opens.
                .task(id: sync.syncCount) {
                    // The file here already: the shelf's list of missing files tells the page, which opens it.
                    guard let book = store.book(bookID), sync.needsFiles(book) else { return }
                    let found = await sync.route(for: book)
                    switch found.step {
                    case .ask, .nowhere:
                        route = found.step
                        lastSeen = SyncCenter.lastSeenLine(found.inputs.lastSeen)
                    default:
                        retryDownload()
                    }
                }
        } else if let fetchProblem {
            ContentUnavailableView {
                Label("Cannot download the book", systemImage: "icloud.slash")
            } description: {
                Text(fetchProblem)
            } actions: {
                Button("Try Again") { retryDownload() }.buttonStyle(.borderedProminent)
                Button("Back to Shelf") { close() }
            }
        } else if let download = sync?.downloads[bookID] {
            VStack(spacing: 16) {
                DownloadRing(fraction: download.fraction, tint: settings.readerTheme.ink)
                    .frame(width: downloadRing)
                Text("Downloading the book…").font(.headline)
                Text(download.line).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                if let stallLine { Text(stallLine).font(.subheadline).foregroundStyle(.secondary) }
                Button("Cancel") { close() }.buttonStyle(.bordered)
            }
            .foregroundStyle(settings.readerTheme.ink)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let model {
            if let failure = model.failure {
                ContentUnavailableView("Cannot open the book", systemImage: "exclamationmark.triangle", description: Text(failure))
                    .onAppear { model.noteFirstFrame() }
            } else if model.content == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if onCover, let book = model.book {
                CoverPage(book: book, chapters: model.chapters.count) {
                    onCover = false
                    // Reading starts: the controls step aside, and the tap on the button does not count against
                    // the hint where to tap, which waited for the text.
                    chrome = false
                    touchedSinceOpen = false
                    model.readerMoved(navigating: true)
                    model.save(.checkpoint)
                }
                .onAppear { model.noteFirstFrame() }
            } else {
                // Three ways to move through the text, chosen in the Text menu: pages that turn, a column that
                // scrolls, or both at once (the column scrolls and a sideways pull turns the page).
                text(model)
                // Text is laid out anew for each chapter; pages are one view for the whole book.
                .id(pager == nil ? model.loadToken : 0)
                // On a shut foldable the column of controls stands beside the text, never over it.
                .padding(.trailing, controls == .side ? railClear : 0)
                // Behind the closed lock of the voice's strip the page takes no touch at all: taps, drags and holds
                // land here, and only remind the reader how the lock opens. The strip with the lock lies above.
                .overlay {
                    if model.listenLocked {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { model.nudgeLock() }
                            #if !os(tvOS)
                            .gesture(DragGesture(minimumDistance: 8).onEnded { _ in model.nudgeLock() })
                            #endif
                            .accessibilityHidden(true)
                    }
                }
                // Above the status line, which stays readable under the controls. The Mac shows the same row as
                // iPhone and iPad, under its window toolbar, so the habit carries over.
                .overlay(alignment: .bottom) {
                    // Kept in place while hidden, so a sheet opened from it stays open when the page is tapped.
                    // visionOS hangs the row under the window (`VisionOrnaments`).
                    // Apple TV displays its two focusable rows over the reading surface.
                    #if !os(tvOS)
                    if showsRow, !Self.rowInOrnament {
                        bottomBar
                            // Where the row stands when shown, before it slides down out of sight.
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                                if frame.width > 0 { rowFrame = frame }
                            }
                            // Away, the row's glass dissolves where it stands and lights up there again
                            // (materializes) when the controls come back, rather than fading and sliding.
                            .environment(\.glassShown, chrome)
                            .allowsHitTesting(chrome)
                            .accessibilityHidden(!chrome)
                    }
                    #endif
                }
                // The strip of a picked-out highlight takes the place of the controls; on a shut foldable the strips
                // stand in the column on the right edge, above the status line.
                .overlay(alignment: .bottom) {
                    if controls == .bottom, !Self.rowInOrnament { strips(model) }
                }
                .overlay {
                    // On a shut foldable the status line stands at the foot of the column on the right edge, under
                    // the strips; it gives way to the bars there while they are shown.
                    if controls == .side {
                        SideRail(overText: { width in if abs(railClear - width) > 0.5 { railClear = width } },
                                 column: { frame in if frame != railFrame { railFrame = frame } }) {
                            VStack(spacing: 8) {
                                strips(model)
                                if pager != nil || !showsTwo {
                                    SideStatus(model: model)
                                        .opacity(chrome ? 0 : 1)
                                        .animation(.easeOut(duration: 0.2), value: chrome)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("reader.sideRail")
                    }
                }
                .animation(.easeOut(duration: 0.2), value: model.search.stepping)
                .animation(.easeOut(duration: 0.2), value: model.narrator.speaking)
                .animation(.easeOut(duration: 0.2), value: model.autoSpeed > 0)
                // The lock opens with the reading's end, and when its button is taken away (it could not be opened else).
                .onChange(of: settings.listenLockShown) { _, shown in if !shown { model.listenLocked = false } }
                .onChange(of: model.listenLocked) { _, locked in
                    if locked {
                        chrome = false
                        showContents = false
                    }
                }
                // A sheet over the text ends auto-scroll, so nothing moves unseen behind it (the Mac keeps its
                // toolbar, so a sheet can open there while the text moves).
                .onChange(of: sheetShown) { _, shown in if shown { model.autoSpeed = 0 } }
                .animation(.easeOut(duration: 0.2), value: model.selectedHighlight)
                .sensoryFeedback(trigger: model.selectedHighlight) { old, new in old == nil && new != nil ? .selection : nil }
                .onChange(of: chrome) { _, shown in if shown { model.select(nil) } }
                // The highlight's strip takes the place of the controls: on the Mac a click picks a highlight while
                // the row is up, so the row steps aside rather than lie under the strip.
                .onChange(of: model.selectedHighlight) { _, picked in if picked != nil { chrome = false } }
                // A spread has a footer under each column instead.
                .modifier(StatusAndSituation(model: model, status: pager != nil || !showsTwo, geometry: geometry, area: $readingArea))
                #if os(tvOS)
                // Apple TV: the text keeps to the TV's own margin at the top and never to the room of the navigation
                // bar, so the controls coming up float over it and nothing is laid out again (the bars float over
                // the text, as on iPhone and iPad).
                .padding(.top, screenTop)
                .ignoresSafeArea(.container, edges: .top)
                #endif
                .overlay(alignment: .topTrailing) {
                    if model.markHere != nil, !chrome {
                        BookmarkRibbon(color: settings.accent.color)
                            .padding(.trailing, max(geometry.profile(settings).margins.right - 4, 10))
                            .ignoresSafeArea(edges: .top)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.2), value: model.markHere?.id)
            }
        } else {
            Color.clear
        }
    }

    static var titlePlacement: ToolbarItemPlacement { .principal }

    /// The book's name opens its card: cover, details, files. It sits on its own glass, lifted above the text
    /// like the buttons beside it.
    @ToolbarContentBuilder
    private var titleItem: some ToolbarContent {
        #if os(iOS) || os(visionOS)
        // The bar gives a title no glass of its own, so it carries its own capsule; the bar's is turned off so
        // there is never glass on glass.
        ToolbarItem(placement: Self.titlePlacement) {
            titleButton.glassEffect(.regular.interactive(), in: Capsule())
        }
        #if os(iOS)
        .sharedBackgroundVisibility(.hidden)
        #endif
        #else
        // On the Mac the name is the window's own title, which moves the window when dragged like any other; the
        // card opens from a button on the right.
        ToolbarItem(placement: .primaryAction) {
            Button("Book details", systemImage: "info.circle") { showCard = true }
                .disabled(listenLocked).readerBarItem()
        }
        #endif
    }

    /// The scrolling column stays mounted except in the background while the voice reads (paused included): only then
    /// does the app keep running there, and its layout and prefetch would spend the CPU the system kills the app for.
    /// Without the voice the app is suspended, and keeping the column spares a blank page on return.
    private func showsScrollColumn(_ model: ReaderModel) -> Bool {
        #if os(iOS)
        scenePhase != .background || !model.narrator.speaking
        #else
        true
        #endif
    }

    /// The text of the book: pages of a book of pages, or the chapter as pages that turn or a column that scrolls.
    @ViewBuilder
    private func text(_ model: ReaderModel) -> some View {
        Group {
            if let pager {
                PageReaderView(model: model, pager: pager, chrome: pageChrome, perform: perform)
                .onAppear { model.noteFirstFrame() }
            } else if geometry.key == nil {
                // The situation (and so one column or two) is known once the window's geometry is committed.
                settings.readerTheme.paper
            } else if textLayout.pages {
                // Two columns always turn pages.
                PagedChapter(model: model, columns: showsTwo ? 2 : 1, chrome: pageChrome, perform: perform) {
                    model.finish()
                    close()
                }
                .transition(.opacity)
            } else if showsScrollColumn(model) {
                FlowChapter(model: model, chrome: pageChrome, perform: perform) {
                    model.finish()
                    close()
                }
                .transition(.opacity)
            } else {
                settings.readerTheme.paper
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), value: showsTwo)
        #if os(iOS) || os(macOS)
        // The system's prompt to download the languages of a book read in translation.
        .modifier(TextTranslationDownloadHost(translation: pager == nil ? model.textTranslation(settings: settings) : nil))
        #endif
        // The keys of the text, from the key map; a key the map does not have goes on to the system.
        .onKeyPress(phases: [.down, .repeat]) { press in key(press) }
    }

    #if os(tvOS)
    /// A swipe or a click on an edge of the Siri Remote's touch surface while the text is bare: left and right turn
    /// the page (a screen back or on in scroll; toward the later pages to the left in a book read from right to
    /// left), up brings up the controls as select does, and down does nothing. One way only turns the page, so the
    /// others are free to reach the controls.
    private func remoteMove(_ direction: MoveCommandDirection) {
        var command: KeyCommand
        switch direction {
        case .left: command = .previousPage
        case .right: command = .nextPage
        case .up:
            showTVControls()
            return
        default: return
        }
        if pager?.rightToLeft == true, direction == .left || direction == .right {
            command = command == .nextPage ? .previousPage : .nextPage
        }
        guard allowedWhileListening(command), isEnabled(command) else { return }
        run(command)
    }

    private func showTVControls() {
        touchedSinceOpen = true
        chrome = true
    }

    /// An action from Apple TV's bar: a panel the row would hang from its button comes up as a sheet.
    private func tvPerform(_ action: ReaderAction) {
        switch action {
        case .theme: showTheme = true
        case .mode: showMode = true
        default: perform(action, inRow: false)
        }
    }

    /// Nothing is over the text on Apple TV: the controls are away, and no sheet, panel, alert, prompt, strip of
    /// buttons or the note of where the book continued from covers it here, and the shelf shows nothing over it
    /// (`overReader`). Only then does the text take the remote (`RemoteControl`). (The voice's problem alert is up
    /// only without the Listen sheet, which `sheetShown` already counts.)
    private var textBare: Bool {
        !chrome && !sheetShown && !askMode && model?.pendingLink == nil && model?.narrator.problem == nil
            && !(removedElsewhere && !removalSeen) && continued == nil && !overReader && !buttonStripShown
    }

    /// The voice's strip, auto-scroll's or the one that steps through finds stands over the text (`strips`, which
    /// shows the highlight's strip in their place): its buttons take the remote.
    private var buttonStripShown: Bool {
        guard let model, model.selected == nil else { return false }
        return model.narrator.speaking || model.autoSpeed > 0 || model.search.stepping
    }

    /// The TV's own margin at the top of the screen, from the app's window (zero before there is one).
    private static var windowTop: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.keyWindow?.safeAreaInsets.top ?? 0
    }

    /// The remote's Back (Menu) button: it puts the controls away, and with them away goes back to the shelf.
    private func remoteBack() {
        if chrome {
            chrome = false
        } else {
            close()
        }
    }
    #endif

    /// The controls as the page shows and hides them. On the Mac a panel hanging from the row keeps the row up
    /// while the text moves behind it (a scroll, a turn): a popover is not closed by a scroll, and the row is its
    /// anchor.
    private var pageChrome: Binding<Bool> {
        Binding {
            chrome
        } set: { shown in
            #if os(macOS)
            if !shown, showsRow, panelsInRow, panelShown { return }
            #endif
            chrome = shown
        }
    }

    private func updateWidth(_ size: CGSize) {
        let rounded = Int(size.width.rounded())
        if rounded != windowWidth { Task { windowWidth = rounded } }
        let whole = CGSize(width: size.width.rounded(), height: size.height.rounded())
        if whole != windowSize { Task { windowSize = whole } }
    }

    /// Where the reader's own controls go in this window: along the bottom, or with the system's bars on the right
    /// edge of a shut foldable (unless the reader chose the bottom there).
    private var controls: ControlPlacement { DuoControls.shared.placement(for: windowSize) }
    /// Two columns are on screen in this window (its own situation and size, never another window's).
    private var showsTwo: Bool { textLayout.columns == 2 }
    /// How the text is shown: as chosen for this window, or, while the book is read in translation, in one
    /// scrolling column; the choices stay and are back once the translation is off.
    private var textLayout: (pages: Bool, columns: Int) {
        ReadingTranslation.layout(chosenPages: geometry.readerMode(settings) == .pages, twoColumns: geometry.showsTwoColumns(settings),
                                  translating: pager == nil && model?.translating == true)
    }
    /// The book is read in translation: it scrolls, in one column.
    private var translating: Bool { pager == nil && model?.translating == true }
    /// Two columns fit this window at the current text size.
    private var twoFit: Bool { geometry.twoColumnsFit(settings) }
    /// Two columns as the row's controls show them: two pages side by side in a book of pages, else the text's.
    private var twoOn: Bool { pager?.twoUp ?? showsTwo }
    /// Two columns can be switched on: two pages always can; two columns of text where they fit.
    private var twoUsable: Bool { pager != nil || (twoFit && !translating) }
    /// This window is the one the reader works in: the settings edited per situation are this window's.
    private var isFrontWindow: Bool {
        #if os(macOS)
        scenePhase == .active && appearsActive
        #else
        scenePhase == .active
        #endif
    }

    /// Names this window's situation in the settings, so margins and columns edited from here are kept for it.
    private func adoptSituation() {
        guard let key = geometry.key else { return }
        if let editing = WindowGeometry.editing, editing !== geometry { return }
        settings.enter(key)
        let fits = geometry.twoColumnsFit(settings)
        if settings.twoColumnsFit != fits { settings.twoColumnsFit = fits }
    }

    /// The row of the reader's own controls along the bottom is there (shown or not): for every book, text or pages,
    /// where the controls go along the bottom.
    private var showsRow: Bool { controls == .bottom }

    /// Where the bars stand while they are away (`readerHiddenBars`): the band of the top bar across the window,
    /// from its top edge (the status bar's place) to the foot of "‹", and the row along the bottom unless a strip
    /// (the voice, auto-scroll, finds, a highlight) stands there in its place. On a shut foldable the bars stand in
    /// the column on the right edge: that column, unless a strip stands in it. Nothing while the controls show, on
    /// the cover or behind the voice's lock.
    private var hiddenBars: [CGRect] {
        guard !chrome, !onCover, !listenLocked, let model, model.content != nil else { return [] }
        if controls == .side {
            let strip = model.selected != nil || model.narrator.speaking || model.autoSpeed > 0 || model.search.stepping
            var bars: [CGRect] = []
            let far: CGFloat = 100_000
            if barFoot > 0 { bars.append(CGRect(x: -far, y: -far, width: 2 * far, height: far + barFoot)) }
            if !strip, railFrame.width > 0 { bars.append(railFrame) }
            return bars
        }
        var bars: [CGRect] = []
        if backFrame.height > 0 {
            let far: CGFloat = 100_000
            bars.append(CGRect(x: -far, y: -far, width: 2 * far, height: far + backFrame.maxY))
        }
        let strip = model.selected != nil || model.narrator.speaking || model.autoSpeed > 0 || model.search.stepping
        if showsRow, !strip, rowFrame.height > 0 { bars.append(rowFrame) }
        return bars
    }

    /// Text and layout opens as a sheet rather than a popover from a button on the side column of a shut foldable
    /// when it is not pinned (More is the system's menu there).
    private var textAsSheet: Bool {
        controls == .side && !pins.contains(.text)
    }

    #if os(visionOS)
    /// A strip stands where the row would (`strips`): its ornament shows while it does.
    private var stripShown: Bool {
        guard let model, textShown else { return false }
        return model.selected != nil
            || (!chrome && ((model.narrator.speaking && scenePhase != .background) || model.autoSpeed > 0 || model.search.stepping))
    }
    #endif

    /// The strips that take the place of the controls while the text is read: a picked-out highlight, the voice,
    /// auto-scroll, stepping through finds.
    @ViewBuilder
    private func strips(_ model: ReaderModel) -> some View {
        // Along the bottom a strip takes the row's place: its glass lights up where the row's dissolved
        // (materializes) and its symbols fade in. In the column of a shut foldable the strips slide in from the edge.
        let swap: AnyTransition = controls == .side ? .move(edge: .trailing).combined(with: .opacity) : .opacity
        if let mark = model.selected {
            HighlightStrip(model: model, mark: mark) { noteFor = mark }
                .environment(\.zoomNamespace, sheets)
                .transition(swap)
        } else if model.narrator.speaking, !chrome, scenePhase != .background {
            SpeechStrip(model: model) { perform(ReaderAction.listen) }
                .transition(swap)
        } else if model.autoSpeed > 0, !chrome {
            AutoScrollStrip(model: model)
                .transition(swap)
        } else if model.search.stepping, !chrome {
            SearchStrip(search: model.search, back: searchReturn.map { Self.backLine($0, in: model.book) }) { hit in
                Task { await model.go(to: hit, wholeParagraph: geometry.readerMode(settings) != .pages) }
            } list: { perform(.search) } goBack: { returnFromSearch() }
                .transition(swap)
        }
    }

    private var titleButton: some View {
        Button { showCard = true } label: {
            // On iPhone and iPad in the accent colour, so the name reads on the glass apart from the text under it; on
            // the Mac in the title bar's own colour, as a window's title is there, and on visionOS in the white of its
            // glass.
            Text(store.book(bookID)?.numberedTitle ?? "").font(.headline).lineLimit(1)
                #if os(macOS) || os(visionOS)
                .foregroundStyle(.primary)
                #else
                .foregroundStyle(settings.accent.tint)
                #endif
                .frame(minWidth: 44, minHeight: 36)
                #if os(iOS) || os(visionOS)
                // The whole capsule of glass around the name is the target, not only the name.
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                #endif
                .contentShape(Capsule())
        }
        #if os(iOS) || os(visionOS)
        // Its glass shows the press.
        .buttonStyle(.plain)
        #else
        .buttonStyle(.pressable)
        #endif
        .accessibilityLabel("Book details")
        .accessibilityValue(store.book(bookID)?.numberedTitle ?? "")
        // A toolbar keeps the title's first measurement; when the window changes width it is laid out anew.
        .id(windowWidth)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Library", systemImage: "chevron.backward", action: close).disabled(listenLocked).readerBarItem()
                .help("Library")
        }
        titleItem
        #if os(macOS)
        // Without the row along the bottom the pinned actions sit at the top, before Contents and the bookmark. A
        // book with the row keeps them there only, as on iPhone and iPad (`showsRow`).
        if !showsRow {
            ToolbarItemGroup(placement: .primaryAction) {
                Group {
                    ForEach(pins) { control(for: $0, inRow: false) }
                    moreMenu(inRow: false)
                }
                .disabled(listenLocked)
                .readerBarItem()
            }
        }
        #endif
        ToolbarItemGroup(placement: .primaryAction) {
            Group {
                // Its shortcut is on the Reader menu's item (`ReaderMenu`).
                Button("Contents", systemImage: "list.bullet") { showContents.toggle() }.help("Contents")
                bookmarkButton.help(Text(String(localized: "Bookmark")))
            }
            .disabled(listenLocked)
            .readerBarItem()
        }
    }

    #if os(tvOS)
    /// Full-width focus sections connect the two rows even when their buttons do not line up.
    private var tvControls: some View {
        VStack {
            HStack(spacing: 24) {
                Button("Library", systemImage: "chevron.backward", action: close)
                    .labelStyle(.iconOnly)
                    .focused($tvFocus, equals: .library)
                Button { showCard = true } label: {
                    Text(verbatim: store.book(bookID)?.numberedTitle ?? "")
                        .lineLimit(1).frame(maxWidth: 600)
                }
                .accessibilityLabel("Book details")
                .accessibilityValue(store.book(bookID)?.numberedTitle ?? "")
                .focused($tvFocus, equals: .details)
                if textShown, !pins.contains(.contents) {
                    Button("Contents", systemImage: "list.bullet") { showContents = true }
                        .labelStyle(.iconOnly)
                        .focused($tvFocus, equals: .action(.contents))
                }
                if textShown, !pins.contains(.bookmark) {
                    Button(title(of: .bookmark), systemImage: symbol(of: .bookmark)) { model?.toggleBookmark() }
                        .labelStyle(.iconOnly)
                        .focused($tvFocus, equals: .action(.bookmark))
                }
            }
            .frame(maxWidth: .infinity)
            .focusSection()
            Spacer()
            if textShown {
                HStack(spacing: 24) {
                    ForEach(pins) { action in
                        actionButton(for: action, inRow: true)
                            .focused($tvFocus, equals: .action(action))
                    }
                    Button { showMore = true } label: {
                        tvActionLabel(symbol: "ellipsis", caption: String(localized: "More"))
                    }
                    .focused($tvFocus, equals: .more)
                }
                .frame(maxWidth: .infinity)
                .focusSection()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("reader.controlRow")
                .onAppear { tvFocus = lastTVControl ?? pins.first.map(TVControl.action) ?? .more }
            }
        }
        .buttonStyle(TVReaderControlStyle())
        .padding(.vertical, 12)
        .onExitCommand(perform: remoteBack)
        .onChange(of: tvFocus) { old, new in
            if let new {
                if old != nil { touchedSinceOpen = true }
                lastTVControl = new
            }
        }
    }

    /// Keep both levels in the same sheet so Back works during consecutive remote presses.
    /// While Theme shows, More stays in the sheet (its focus kept for Back) but takes no room, so the sheet fits the
    /// themes instead of keeping More's height with empty space above and below them.
    private var tvMorePanel: some View {
        ZStack {
            morePanel(inRow: false)
                .frame(maxHeight: showMoreTheme ? 0 : nil)
                .clipped()
                .opacity(showMoreTheme ? 0 : 1)
                .disabled(showMoreTheme)
                .accessibilityHidden(showMoreTheme)
            if showMoreTheme {
                ThemePanel(selection: settings.readerTheme) { theme in
                    settings.readerTheme = theme
                    showMoreTheme = false
                }
                .tint(settings.accent.tint)
                .panelSurface()
                .hiddenUnderLock()
                .onExitCommand { showMoreTheme = false }
            }
        }
        .onChange(of: showMoreTheme) { _, showing in
            if !showing { moreThemeFocused = true }
        }
    }

    private func tvActionLabel(symbol: String, caption: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title3)
            Text(verbatim: caption).font(.caption).lineLimit(1).minimumScaleFactor(0.65)
        }
        .frame(width: 160)
    }
    #endif

    /// The bar with every item ranked, so the lowest-ranked items are dropped first when the bar is short of room.
    #if !os(tvOS)
    @available(iOS 27.0, macOS 27.0, *)
    @available(visionOS, unavailable)
    @ToolbarContentBuilder
    private var rankedToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Library", systemImage: "chevron.backward", action: close).disabled(listenLocked).readerBarItem()
        }
        .visibilityPriority(.high)
        titleItem.visibilityPriority(ToolbarRank.priority(pins.count + 2))
        #if os(macOS)
        // The pinned actions, the mode and More sit in the window's bar only without the row along the bottom; with
        // the row they are there alone, as on iPhone and iPad, never twice.
        if !showsRow {
            pinItems(.primaryAction)
            ToolbarItem(placement: .primaryAction) { moreMenu(inRow: false).disabled(listenLocked).readerBarItem() }
                .visibilityPriority(.high)
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            // Its shortcut is on the Reader menu's item (`ReaderMenu`).
            Button("Contents", systemImage: "list.bullet") {
                // On the side column of a shut foldable it opens on the chapters, as its name says.
                if controls == .side { perform(.contents, inRow: false) } else { showContents.toggle() }
            }
            .disabled(listenLocked).readerBarItem()
        }
        .visibilityPriority(.high)
        ToolbarItem(placement: .primaryAction) { bookmarkButton.disabled(listenLocked).readerBarItem() }
            .visibilityPriority(ToolbarRank.priority(0))
        #if os(iOS) || os(visionOS)
        if controls == .side {
            // Contents and the bookmark are in the bar already.
            pinItems(.bottomBar, leaving: [.contents, .bookmark])
            ToolbarOverflowMenu { moreItems(inRow: false) }
        }
        #endif
    }
    #endif

    #if !os(tvOS)
    /// The pinned actions in a bar (the Mac's toolbar, the side column of a shut foldable), one fixed slot each
    /// (`ReaderAction.maxPins`), less those in `leaving`. Items made by a `ForEach` were built once, on the first
    /// render, and never again: they kept a reader with no model (Listen and Search opened empty), the panel flags
    /// and the bookmark's name and symbol of that moment, so a panel opened from the row also opened from the
    /// toolbar and the two closed each other. Fixed slots are built anew on every change.
    @available(iOS 27.0, macOS 27.0, *)
    @available(visionOS, unavailable)
    @ToolbarContentBuilder
    private func pinItems(_ placement: ToolbarItemPlacement, leaving: Set<ReaderAction> = []) -> some ToolbarContent {
        let shown = pins.filter { !leaving.contains($0) }
        pinItem(0, of: shown, placement)
        pinItem(1, of: shown, placement)
        pinItem(2, of: shown, placement)
        pinItem(3, of: shown, placement)
        pinItem(4, of: shown, placement)
    }

    @available(iOS 27.0, macOS 27.0, *)
    @available(visionOS, unavailable)
    @ToolbarContentBuilder
    private func pinItem(_ index: Int, of shown: [ReaderAction], _ placement: ToolbarItemPlacement) -> some ToolbarContent {
        if index < shown.count {
            ToolbarItem(placement: placement) { barPin(shown[index]) }
                .visibilityPriority(ToolbarRank.priority(index + 1))
        }
    }

    @ViewBuilder
    private func barPin(_ action: ReaderAction) -> some View {
        #if os(macOS)
        control(for: action, inRow: false).disabled(listenLocked).readerBarItem()
        #else
        control(for: action, inRow: false)
        #endif
    }
    #endif

    /// The lock of the voice's strip is closed: the reader's own buttons rest too (the Mac keeps its toolbar
    /// on screen; elsewhere the controls are away while the page is locked).
    private var listenLocked: Bool { model?.listenLocked ?? false }

    private var bookmarkButton: some View {
        let marked = model?.markHere != nil
        return Button(marked ? "Remove bookmark" : "Add bookmark", systemImage: marked ? "bookmark.fill" : "bookmark") {
            model?.toggleBookmark()
        }
        .controlCaption(String(localized: "Bookmark"))
    }

    /// The pinned actions along the bottom edge, on one capsule of glass over the text, with More at the end
    /// (`GlassControls`, the same on every device). They come and go with the other controls and never move the
    /// text. The one touched reacts at once, a touch anywhere on its circle fires it, and a menu or a panel opens
    /// out of its own button.
    private var bottomBar: some View {
        GlassControls(spacing: 4) {
            ForEach(pins) { control(for: $0, inRow: true) }
            moreMenu(inRow: true)
        }
        // Clear of the screen's sides, so the lens of a pressed control at either end stays on screen.
        .modifier(ScreenCornerMargin(corner: screenCorner))
        .padding(.bottom, 8)
        #if os(macOS)
        // A panel from the row grows no taller than the window has room above the row, less the popover's own frame
        // and arrow: a taller one is moved under its button as it grows (finds coming in, a section opening).
        .environment(\.panelTallest, rowFrame.minY > 0 ? min(PanelSize.tallest, max(160, rowFrame.minY - 48)) : PanelSize.tallest)
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.controlRow")
    }

    /// The flag a panel is shown by, for one button: the panel's own flag on the button it hangs from (`here`: its
    /// own button, or More when it has none), and on the Mac only in the bar it was opened from; false on every
    /// other button, so a panel never shows twice.
    private func hanging(_ flag: Binding<Bool>, here: Bool, inRow: Bool) -> Binding<Bool> {
        #if os(macOS)
        guard inRow == panelsInRow else { return .constant(false) }
        #endif
        return here ? flag : .constant(false)
    }

    /// Where a panel's arrow points on the Mac: from the row along the bottom the panel opens upward, from the
    /// window's toolbar downward. Elsewhere the system decides.
    private func arrowEdge(inRow: Bool) -> Edge? {
        #if os(macOS)
        inRow ? .top : .bottom
        #else
        nil
        #endif
    }

    /// One action as a toolbar button, in the row along the bottom (`inRow`) or in the toolbar, with its short name.
    private func control(for action: ReaderAction, inRow: Bool) -> some View {
        actionButton(for: action, inRow: inRow).controlCaption(action.caption)
            // A sheet it opens (Listen, Search, Bookmarks and notes, Replace) grows out of it.
            .zoomSource(ReaderSheetSource.action(action), in: inRow ? sheets : nil)
    }

    /// The control a sheet opened for `action` grows out of: its own button on the row, or More when it is not
    /// pinned; none while the controls are away (a key opened it), when the sheet comes up the usual way.
    private func sheetZoom(_ action: ReaderAction) -> (source: ReaderSheetSource, namespace: Namespace.ID?) {
        let shown = chrome && controls == .bottom
        return (pins.contains(action) ? .action(action) : .more, shown ? sheets : nil)
    }

    @ViewBuilder
    private func actionButton(for action: ReaderAction, inRow: Bool) -> some View {
        #if os(tvOS)
        Button {
            tvPerform(action)
        } label: {
            tvActionLabel(symbol: symbol(of: action), caption: action.caption)
        }
        .accessibilityLabel(title(of: action))
        #else
        @Bindable var settings = settings
        switch action {
        case .contents, .bookmark:
            Button(title(of: action), systemImage: symbol(of: action)) { perform(action, inRow: inRow) }
                .accessibilityIdentifier(Self.identifier(action))
        case .mode:
            modeControl(inRow: inRow)
        case .theme:
            Button(action.label, systemImage: action.systemImage) {
                panelsInRow = inRow
                showTheme = true
            }
                .popover(isPresented: hanging($showTheme, here: true, inRow: inRow), arrowEdge: arrowEdge(inRow: inRow)) {
                    themePanel
                }
        case .text:
            Button(action.label, systemImage: action.systemImage) { perform(action, inRow: inRow) }
                .popover(isPresented: hanging($showText, here: pins.contains(.text), inRow: inRow),
                         arrowEdge: arrowEdge(inRow: inRow)) { textSheet }
        case .twoPages:
            // Where two columns do not fit, the control stays in its place but cannot be used.
            Button(action.label, systemImage: action.systemImage) { perform(action) }
                .switchedOn(twoOn)
                .disabled(!twoUsable)
        case .lockRotation:
            Button(action.label, systemImage: action.systemImage) { perform(action) }
                .switchedOn(settings.rotationLocked)
        case .autoScroll:
            Button(action.label, systemImage: action.systemImage) { perform(action) }
                .switchedOn((model?.autoSpeed ?? 0) > 0)
        #if os(macOS)
        case .listen:
            Button(action.label, systemImage: action.systemImage) { perform(action, inRow: inRow) }
                .popover(isPresented: hanging($showListen, here: true, inRow: inRow), arrowEdge: arrowEdge(inRow: inRow)) {
                    listenPanel
                }
        case .search:
            Button(action.label, systemImage: action.systemImage) { perform(action, inRow: inRow) }
                .popover(isPresented: hanging($showSearch, here: true, inRow: inRow), arrowEdge: arrowEdge(inRow: inRow)) {
                    searchPanel
                }
        #endif
        default:
            Button(action.label, systemImage: action.systemImage) { perform(action, inRow: inRow) }
        }
        #endif
    }

    /// An action's name as its button says it now: the bookmark says what a press does to this page.
    private func title(of action: ReaderAction) -> String {
        guard action == .bookmark else { return action.label }
        return model?.markHere != nil ? String(localized: "Remove bookmark") : String(localized: "Add bookmark")
    }

    /// An action's symbol as its button shows it now: the bookmark is filled while this page has one.
    private func symbol(of action: ReaderAction) -> String {
        action == .bookmark && model?.markHere != nil ? "bookmark.fill" : action.systemImage
    }

    /// The name the UI tests know a pinned button by.
    static func identifier(_ action: ReaderAction) -> String { "reader.action.\(action.rawValue)" }

    /// Everything not pinned, then the way to choose what is: a panel hanging from its button on every device.
    /// Text and layout hangs from it when it has no button of its own; on the Mac so do Listen and Search.
    @ViewBuilder
    private func moreMenu(inRow: Bool) -> some View {
        Button("More", systemImage: "ellipsis") {
            panelsInRow = inRow
            showMore = true
        }
        .zoomSource(ReaderSheetSource.more, in: inRow ? sheets : nil)
        .popover(isPresented: hanging($showMore, here: true, inRow: inRow), arrowEdge: arrowEdge(inRow: inRow)) {
            morePanel(inRow: inRow)
        }
        .popover(isPresented: hanging($showText, here: !pins.contains(.text), inRow: inRow),
                 arrowEdge: arrowEdge(inRow: inRow)) { textSheet }
        #if os(macOS)
        .popover(isPresented: hanging($showListen, here: !pins.contains(.listen), inRow: inRow),
                 arrowEdge: arrowEdge(inRow: inRow)) { listenPanel }
        .popover(isPresented: hanging($showSearch, here: !pins.contains(.search), inRow: inRow),
                 arrowEdge: arrowEdge(inRow: inRow)) { searchPanel }
        #endif
    }

    /// The mode the page is shown in now: two columns always turn pages, whatever mode is chosen. A book of pages
    /// has its own mode, Pages or Scroll, with the same names and symbols.
    private var shownMode: ReaderMode {
        if let pager { return pager.vertical ? .scroll : .pages }
        return textLayout.pages ? .pages : .scroll
    }

    /// Chooses Pages or Scroll: for the book of pages open, else for the text in this window's situation.
    private func choose(_ mode: ReaderMode) {
        if let pager {
            pager.change { $0.choose(mode: mode == .scroll ? .scroll : .pages) }
        } else {
            geometry.choose(mode, in: settings)
        }
    }

    /// Pages or scroll, in a panel of its own; the button shows the mode in use.
    @ViewBuilder
    private func modeControl(inRow: Bool) -> some View {
        Button {
            panelsInRow = inRow
            showMode = true
        } label: {
            Label("Reading mode", systemImage: shownMode.systemImage)
        }
        // Named by the mode in use, so it does not read as the contents.
        .controlCaption(shownMode.menuTitle)
        .accessibilityIdentifier("reader.modeButton")
        .accessibilityValue(shownMode.menuTitle)
        .popover(isPresented: hanging($showMode, here: true, inRow: inRow), arrowEdge: arrowEdge(inRow: inRow)) {
            modePanel
        }
    }

    /// The modes (`ReaderMode`), each with its symbol. With two columns on screen the choice waits: they turn
    /// pages in every mode.
    @ViewBuilder
    private var modePicker: some View {
        Picker("Reading mode", selection: Binding(get: { shownMode }, set: { choose($0) })) {
            ForEach(ReaderMode.allCases) { Label($0.menuTitle, systemImage: $0.systemImage).tag($0) }
        }
        .pickerStyle(.inline)
        .disabled(twoOn || translating)
        if translating {
            Text(TextSheet.translationNote)
        } else if twoOn {
            Text("Two columns are read by turning pages. To scroll, choose one column.")
        }
    }

    /// What More offers: every action not pinned that works for this book (`ReaderAction`, the same list the row
    /// pins from).
    private func moreActions(inRow: Bool) -> [ReaderAction] {
        settings.unpinned(for: capabilities)
    }

    /// What More holds as the system's menu (the overflow of the side column on a shut foldable): the actions not
    /// pinned, then the toolbar editor.
    @ViewBuilder
    private func moreItems(inRow: Bool) -> some View {
        let visible = moreActions(inRow: inRow)
        let bookActions = visible.filter { !$0.adjustsPage }
        let pageActions = visible.filter(\.adjustsPage)
        if !bookActions.isEmpty {
            Section { ForEach(bookActions) { moreAction($0) } }
        }
        if !pageActions.isEmpty {
            Section { ForEach(pageActions) { moreAction($0) } }
        }
        Divider()
        Button("Edit toolbar…", systemImage: "slider.horizontal.3") { showEditor = true }
    }

    /// The reader's panels, in the look of Text and layout (`ReaderPanels.swift`), the same on every device. A choice
    /// of theme or mode closes its panel, as a menu would.
    private var themePanel: some View {
        ThemePanel(selection: settings.readerTheme) { theme in
            settings.readerTheme = theme
            showTheme = false
        }
        .tint(settings.accent.tint)
        .panelSurface()
        .hiddenUnderLock()
    }

    private var modePanel: some View {
        PanelPage("Reading mode") {
            PanelCard {
                ModeChoice(selection: shownMode, twoColumns: twoOn, translating: translating) { mode in
                    choose(mode)
                    showMode = false
                }
            }
        }
        .tint(settings.accent.tint)
        .panelSurface()
        .hiddenUnderLock()
    }

    /// More as a panel: the same items as the menu elsewhere (`moreItems`), as rows on cards. An action closes the
    /// panel first; a panel it opens then hangs from More.
    private func morePanel(inRow: Bool) -> some View {
        let visible = moreActions(inRow: inRow)
        let bookActions = visible.filter { !$0.adjustsPage }
        let pageActions = visible.filter(\.adjustsPage)
        return PanelPage("More") {
            if !bookActions.isEmpty {
                PanelCard {
                    ForEach(Array(bookActions.enumerated()), id: \.element) { index, action in
                        if index > 0 { Divider() }
                        morePanelRow(action, inRow: inRow)
                    }
                }
            }
            if !pageActions.isEmpty {
                PanelCard {
                    ForEach(Array(pageActions.enumerated()), id: \.element) { index, action in
                        if index > 0 { Divider() }
                        morePanelRow(action, inRow: inRow)
                    }
                }
            }
            PanelCard {
                PanelChoice("Edit toolbar…", systemImage: "slider.horizontal.3") { fromMore { showEditor = true } }
            }
        }
        .tint(settings.accent.tint)
        .panelSurface()
        .hiddenUnderLock()
    }

    /// One item of the More panel: a switch for an action that is on or off, the themes for Theme, else a row that
    /// carries the action out.
    @ViewBuilder
    private func morePanelRow(_ action: ReaderAction, inRow: Bool) -> some View {
        @Bindable var settings = settings
        switch action {
        case .theme:
            #if os(tvOS)
            Button { showMoreTheme = true } label: {
                PanelItemRow(title: Text(action.label), icon: Image(systemName: action.systemImage)) {
                    Text(settings.readerTheme.label).foregroundStyle(.secondary)
                }
            }
            .focused($moreThemeFocused)
            #else
            PanelItemRow(title: Text(action.label), icon: Image(systemName: action.systemImage)) {
                Picker(selection: $settings.readerTheme) {
                    ForEach(ReaderTheme.allCases) { Text($0.label).tag($0) }
                } label: { Text(action.label) }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            #endif
        case .twoPages:
            PanelToggle(title: action.label, systemImage: action.systemImage,
                        isOn: Binding(get: { twoOn }, set: { _ in perform(action) }))
                .disabled(!twoUsable)
        case .lockRotation:
            PanelToggle(title: action.label, systemImage: action.systemImage,
                        isOn: Binding(get: { settings.rotationLocked }, set: { _ in perform(action) }))
        case .autoScroll:
            PanelToggle(title: action.label, systemImage: action.systemImage,
                        isOn: Binding(get: { (model?.autoSpeed ?? 0) > 0 }, set: { _ in perform(action) }))
        case .mode:
            Text("Reading mode").font(.headline).accessibilityAddTraits(.isHeader)
            ModeChoice(selection: shownMode, twoColumns: twoOn, translating: translating) { mode in
                choose(mode)
                showMore = false
            }
            .accessibilityIdentifier("reader.modeMenu")
        case .direction:
            if let pager {
                // The whole row opens the choices.
                Menu {
                    directionPicker(pager).pickerStyle(.inline)
                        // The panel's switch style would reach the choices and grey them out: a menu item is no switch.
                        .toggleStyle(.automatic)
                } label: {
                    PanelItemRow(title: Text(action.label), icon: Image(systemName: pager.direction.systemImage)) {
                        HStack(spacing: 4) {
                            Text(pager.chosenDirection?.label ?? String(localized: "Automatic"))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        // The value is never broken; a long name goes onto a second line, as on the switches' rows.
                        .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.pressable)
                .menuIndicator(.hidden)
                .accessibilityValue(pager.direction.label)
            }
        case .cropMargins, .splitPages, .matchTheme:
            PanelToggle(title: action.label, systemImage: action.systemImage, isOn: pageSwitch(action))
        case .pageLayout:
            PanelToggle(title: action.label, systemImage: action.systemImage,
                        isOn: Binding(get: { model?.adapted ?? false }, set: { _ in perform(action) }))
                .accessibilityIdentifier("reader.pageLayout")
        case .translate:
            Group {
                if let pager {
                    PageTranslateMenu(pager: pager)
                } else {
                    textTranslateMenu
                }
            }
            .labelStyle(PanelLabelStyle())
            .menuStyle(.button)
            .buttonStyle(.pressable)
            .menuIndicator(.hidden)
        case .series:
            if let pager {
                PageSeriesButton(pager: pager)
                    .labelStyle(PanelLabelStyle())
                    .buttonStyle(.pressable)
            }
        default:
            PanelChoice(title(of: action), systemImage: symbol(of: action)) { fromMore { perform(action, inRow: inRow) } }
        }
    }

    /// Closes More, then does what was chosen in it: a panel it opens hangs from the same button, so it waits until
    /// More has begun to close.
    private func fromMore(_ then: @escaping () -> Void) {
        showMore = false
        Task { then() }
    }

    /// Search, as a sheet or (on the Mac) a popover.
    @ViewBuilder
    private var searchPanel: some View {
        if let model {
            SearchSheet(model: model, search: model.search) { index in
                // The first find this search goes to: the place before it is where "Return to where I was" leads.
                if !model.search.stepping { model.search.returnPlace = model.here }
                model.search.current = index
                chrome = false
                let hit = model.search.hits[index]
                model.readerMoved(navigating: true)
                Task {
                    await model.go(to: hit, wholeParagraph: geometry.readerMode(settings) != .pages)
                    await model.listenHere()
                }
            }
            .environment(settings).tint(settings.accent.tint)
            .panelSurface()
            .hiddenUnderLock().sheetWidth()
        }
    }

    /// Listen, as a sheet or (on the Mac) a popover.
    @ViewBuilder
    private var listenPanel: some View {
        if let model {
            ListenSheet(model: model) { listen() }
                .environment(settings).tint(settings.accent.tint)
                .panelSurface()
                .hiddenUnderLock().sheetWidth()
        }
    }

    @ViewBuilder
    private func moreAction(_ action: ReaderAction) -> some View {
        @Bindable var settings = settings
        switch action {
        case .theme:
            Picker(selection: $settings.readerTheme) {
                ForEach(ReaderTheme.allCases) { Text($0.label).tag($0) }
            } label: { Label(action.label, systemImage: action.systemImage) }
            .pickerStyle(.menu)
        case .twoPages:
            Toggle(isOn: Binding(get: { twoOn }, set: { _ in perform(action) })) {
                Label(action.label, systemImage: action.systemImage)
            }
            .disabled(!twoUsable)
        case .lockRotation:
            Toggle(isOn: Binding(get: { settings.rotationLocked }, set: { _ in perform(action) })) {
                Label(action.label, systemImage: action.systemImage)
            }
        case .autoScroll:
            Toggle(isOn: Binding(get: { (model?.autoSpeed ?? 0) > 0 }, set: { _ in perform(action) })) {
                Label(action.label, systemImage: action.systemImage)
            }
        case .mode:
            Menu {
                modePicker
            } label: {
                Label("Reading mode", systemImage: shownMode.systemImage)
            }
            .accessibilityIdentifier("reader.modeMenu")
        case .direction:
            if let pager {
                directionPicker(pager)
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("pages.direction")
            }
        case .cropMargins, .splitPages, .matchTheme:
            Toggle(isOn: pageSwitch(action)) { Label(action.label, systemImage: action.systemImage) }
        case .pageLayout:
            Toggle(isOn: Binding(get: { model?.adapted ?? false }, set: { _ in perform(action) })) {
                Label(action.label, systemImage: action.systemImage)
            }
            .accessibilityIdentifier("reader.pageLayout")
        case .translate:
            if let pager { PageTranslateMenu(pager: pager) } else { textTranslateMenu }
        case .series:
            if let pager { PageSeriesButton(pager: pager) }
        default:
            Button(title(of: action), systemImage: symbol(of: action)) { perform(action) }
        }
    }

    /// What the open book's content can do: the row, More, the toolbar editor and the keys offer only the actions
    /// that apply to it (`ReaderAction.applies(to:)`), one catalog for every kind of book. A book of pages decides by
    /// its pages (a scan has no text to search, a PDF with text has); a book of text has text that flows. Its
    /// Reading mode and Two columns are a book of pages' own Pages or Scroll and two pages side by side.
    private var capabilities: ReaderCapabilities {
        var content = pager?.capabilities ?? model?.textCapabilities ?? .flowingBook
        // A book of pages with text, shown as its pages or (Adapted) as text: Original/Adapted switches between them.
        if model?.adaptable == true { content.insert(.adaptable) }
        return content
    }

    /// The Translate menu of a book of text, the same as a book of pictures has; nothing where Apple's
    /// translator isn't.
    @ViewBuilder
    private var textTranslateMenu: some View {
        #if os(iOS) || os(macOS)
        if let translation = model?.textTranslation(settings: settings) { TextTranslateMenu(translation: translation) }
        #endif
    }

    /// The pinned actions the row shows for this book: one list of pins for every kind of book, without what does
    /// not apply to this one, which takes no place in the row.
    private var pins: [ReaderAction] { settings.shownPins(for: capabilities) }

    private func fits(_ action: ReaderAction) -> Bool {
        action.isAvailable && action.applies(to: capabilities)
    }

    /// The reading direction of a book of pages as a value beside its name in More: Automatic follows the series,
    /// the file or the language, and the symbol beside the name shows the way it reads now.
    private func directionPicker(_ pager: PageReaderModel) -> some View {
        Picker(ReaderAction.direction.label, selection: Binding(get: { pager.chosenDirection },
                                                                set: { value in pager.change { $0.choose(direction: value) } })) {
            Text("Automatic").tag(PageDirection?.none)
            ForEach(PageDirection.reading, id: \.self) { Text($0.label).tag(PageDirection?.some($0)) }
        }
        .accessibilityValue(pager.direction.label)
    }

    /// Cutting margins, wide pages in halves and the theme's colours of a book of pages, as switches in More.
    private func pageSwitch(_ action: ReaderAction) -> Binding<Bool> {
        Binding(get: {
            guard let pager else { return false }
            return switch action {
            case .cropMargins: pager.cropping
            case .splitPages: pager.split
            default: pager.matchesTheme
            }
        }, set: { _ in perform(action) })
    }

    private var textSheet: some View {
        Group {
            if let pager {
                // For a book of pages, Text and layout is how its pages are shown.
                PageSettingsSheet(pager: pager, store: store)
            } else {
                // A sheet or a toolbar's popover hangs outside the page that carries the window's geometry.
                TextSheet(translating: translating).environment(\.windowGeometry, geometry)
            }
        }
            .panelSurface()
            .hiddenUnderLock().sheetWidth()
            // On a phone the controls sit low, so the page stays readable above them and changes as you drag.
            .presentationCompactAdaptation(.sheet)
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            .presentationDragIndicator(.visible)
    }

    /// Starts counting the time with the book for the statistics.
    private func startClock(_ model: ReaderModel?) {
        guard let model, model.clock == nil, let stats,
              Features.shared.isOn(.statistics), settings.keepStats else { return }
        model.clock = ReadingClock(stats: stats, book: bookID, narrator: model.narrator, active: clockRuns) { [settings] in
            Features.shared.isOn(.statistics) && settings.keepStats
        }
        model.clock?.autoScrolling = model.autoSpeed > 0
    }

    /// Reading time counts while the book is in front: the app active, the window in focus, the lock open.
    /// Listening counts on its own, whatever this says.
    private var clockRuns: Bool {
        #if os(macOS)
        let focused = appearsActive && NSApp.isActive
        #else
        let focused = true
        #endif
        return scenePhase == .active && focused && !(lock?.locked ?? false)
    }

    private func updateClock() {
        model?.clock?.setActive(clockRuns)
    }

    #if DEBUG
    private func playFromOutsideIfAsked() async {
        guard UITestMode.isOn, let delay = Double(CommandLine.value(after: "-uiTestPlayAfter") ?? "") else { return }
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        MediaKeys.shared.handle(.togglePlayPause)
    }
    #endif

    /// The voice's player came up (`ReaderModel.playerCalls`): it takes the place of the controls, is shown over the
    /// text rather than the cover, and is not hidden under a picked highlight's strip.
    private func showPlayer() {
        onCover = false
        chrome = false
        model?.select(nil)
    }

    /// Reads aloud from the first sentence on the screen, or goes on from the sentence being read with the
    /// voice as it is set now.
    private func listen() {
        guard let model else { return }
        // Either way the voice's player comes up once the voice reads (`ReaderModel.playerCalls`).
        if model.narrator.speaking {
            model.restartVoice(settings: settings)
        } else {
            model.startListeningFromScreen(settings: settings)
        }
    }

    /// True while a panel that hangs from a button (a popover on the Mac) is open.
    private var panelShown: Bool {
        showText || showSearch || showListen || showTheme || showMode || showMore
    }

    /// True while any sheet, popover or the contents covers the text or draws the eye from it.
    private var sheetShown: Bool {
        return showContents || showText || showEditor || showNotes || showSearch || showListen || showReplace || noteFor != nil
            || showCard || showTheme || showMode || showMore
    }

    // MARK: Keys and menus

    /// What the menu bar can do with this reader.
    private var commands: ReaderCommandActions {
        var findStep: ((Int) -> Void)?
        if model?.search.stepping == true, !sheetShown, allowedWhileListening(.nextPage) { findStep = stepFind }
        return ReaderCommandActions(run: run, isEnabled: isEnabled, isOn: isOn, textHasKeys: !sheetShown,
                                    playing: model.map { $0.narrator.speaking && !$0.narrator.paused } ?? false,
                                    textSearch: fits(.search), findStep: findStep)
    }

    /// Find Next (1) or Find Previous (-1): the next or previous find of the search, as the strip's arrows. It moves
    /// the text, so not while the voice holds it nor behind a sheet.
    private func stepFind(_ direction: Int) {
        guard let model, let hit = model.search.step(direction) else { return }
        Task { await model.go(to: hit, wholeParagraph: geometry.readerMode(settings) != .pages) }
    }

    /// A key pressed while the text has the focus: the action the key map gives it, if any.
    private func key(_ press: KeyPress) -> KeyPress.Result {
        guard !sheetShown, let chord = KeyChord(press), var command = KeySettings.shared.map.command(for: chord, textSearch: fits(.search))
        else { return .ignored }
        // The arrow toward the later pages goes on: the left one in a book read from right to left.
        if pager?.rightToLeft == true, chord.modifiers.isEmpty, chord.key == .leftArrow || chord.key == .rightArrow {
            if command == .nextPage { command = .previousPage } else if command == .previousPage { command = .nextPage }
        }
        // Holding a key down repeats only the steps through the text.
        if press.phase == .repeat, command.step == nil { return .handled }
        // While the voice holds the text a step does nothing, and the key does not go on to scroll the text either.
        if !allowedWhileListening(command) { return .handled }
        guard isEnabled(command) else { return .ignored }
        run(command)
        return .handled
    }

    /// Whether a command may run while the book is read aloud: the voice holding the text stops the steps through
    /// it, and a closed lock everything but the voice's own commands (`ListenHold`).
    private func allowedWhileListening(_ command: KeyCommand) -> Bool {
        guard let model else { return true }
        #if os(macOS)
        let fullScreenWorks = true
        #else
        let fullScreenWorks = false
        #endif
        return model.listenHold(settings).allows(command, fullScreenWorks: fullScreenWorks)
    }

    private func isEnabled(_ command: KeyCommand) -> Bool {
        guard let model, model.content != nil, model.failure == nil, !onCover else { return command == .library }
        guard allowedWhileListening(command) else { return false }
        switch command {
        case .jumpBack: return model.jumps.canGoBack
        case .jumpForward: return model.jumps.canGoForward
        case .search: return fits(.search)
        case .listen: return fits(.listen)
        case .nextSentence, .previousSentence: return model.narrator.speaking
        case .textSettings: return true
        case .twoColumns: return fits(.twoPages) && twoUsable
        case .allPages: return fits(.allPages)
        case .autoScroll: return fits(.autoScroll)
        case .autoScrollFaster: return fits(.autoScroll) && settings.autoSpeed < 9
        case .autoScrollSlower: return fits(.autoScroll) && settings.autoSpeed > 1
        case .fontBigger: return pager == nil && settings.fontSize < TextStyle.fontSizeRange.upperBound
        case .fontSmaller: return pager == nil && settings.fontSize > TextStyle.fontSizeRange.lowerBound
        default: return true
        }
    }

    private func isOn(_ command: KeyCommand) -> Bool {
        switch command {
        case .twoColumns: twoOn
        case .autoScroll: (model?.autoSpeed ?? 0) > 0
        default: false
        }
    }

    /// Carries out an action from a key or the menu bar.
    private func run(_ command: KeyCommand) {
        guard let model else {
            if command == .library { close() }
            return
        }
        guard allowedWhileListening(command) else { return }
        if let step = command.step {
            model.select(nil)
            model.ask(step)
            return
        }
        switch command {
        case .jumpBack: Task { await model.goBack() }
        case .jumpForward: Task { await model.goForward() }
        case .contents: showContents.toggle()
        case .allPages: perform(.allPages)
        case .bookmark: model.toggleBookmark()
        case .search: perform(.search)
        case .library: close()
        case .listen: perform(TapAction.listen)
        case .nextSentence, .previousSentence:
            let direction = command == .nextSentence ? 1 : -1
            Task { await model.narrator.skip(direction, settings: settings) }
        case .textSettings: perform(.text)
        case .twoColumns: perform(.twoPages)
        case .nextTheme: perform(.theme)
        case .autoScroll: perform(.autoScroll)
        case .autoScrollFaster, .autoScrollSlower:
            let speed = min(max(settings.autoSpeed + (command == .autoScrollFaster ? 1 : -1), 1), 9)
            settings.autoSpeed = speed
            if model.autoSpeed > 0 { model.autoSpeed = speed }
        case .fontBigger, .fontSmaller:
            let range = TextStyle.fontSizeRange
            settings.fontSize = min(max(settings.fontSize + (command == .fontBigger ? 1 : -1), range.lowerBound), range.upperBound)
        case .fullScreen:
            #if os(macOS)
            NSApp.keyWindow?.toggleFullScreen(nil)
            #else
            // A window on iPad or iPhone fills its screen already: the text alone, without the controls.
            chrome.toggle()
            #endif
        default: break
        }
    }

    /// Carries out an action from a key, the menu bar, a strip or a tap zone. On the Mac a panel it opens hangs from
    /// the row along the bottom whenever the book has one, and the row comes up for it: the row is always laid out,
    /// while a toolbar button may sit in the overflow menu of a narrow window and leave the panel nothing to hang
    /// from. A panel already open keeps its bar, so the open one is not moved to another button.
    private func perform(_ action: ReaderAction) {
        #if os(macOS)
        let opensPanel = [ReaderAction.text, .search, .listen].contains(action)
        let inRow = panelShown ? panelsInRow : showsRow
        if opensPanel, inRow, !chrome { chrome = true }
        perform(action, inRow: inRow)
        #else
        perform(action, inRow: chrome && showsRow)
        #endif
    }

    /// Carries out an action from a button of the row along the bottom (`inRow`) or the toolbar, or from More.
    private func perform(_ action: ReaderAction, inRow: Bool) {
        panelsInRow = inRow
        switch action {
        case .contents:
            // Opens on the chapters, as its name says; the top bar's Contents opens on the tab last shown.
            if !showContents { UserDefaults.standard.set(PanelTab.chapters.rawValue, forKey: "reader.panel.tab") }
            showContents.toggle()
        case .bookmark: model?.toggleBookmark()
        case .mode:
            showMode = true
        case .theme: settings.readerTheme = settings.readerTheme.next
        case .text:
            adoptSituation()
            showText = true
        case .twoPages:
            if let pager {
                // Two pages side by side turn, as two columns of text do: choosing them leaves the scroll.
                let two = !pager.twoUp
                pager.change {
                    $0.spread = two ? .double : .single
                    if two, pager.vertical { $0.choose(mode: .pages) }
                }
                return
            }
            // Kept for this situation only: the phone held upright keeps its own choice.
            guard twoFit else { return }
            adoptSituation()
            settings.columns = showsTwo ? 1 : 2
        case .lockRotation:
            settings.rotationLocked.toggle()
            #if os(iOS) || os(visionOS)
            RotationLock.apply(locked: settings.rotationLocked)
            #endif
        case .bookmarks:
            model?.select(nil)
            showNotes = true
        case .search:
            model?.select(nil)
            showSearch = true
        case .listen:
            model?.select(nil)
            showListen = true
        case .replace:
            model?.select(nil)
            showReplace = true
        case .autoScroll:
            guard let model else { return }
            if model.autoSpeed > 0 {
                model.stopAutoScroll()
            } else {
                model.select(nil)
                chrome = false
                model.startAutoScroll(speed: settings.autoSpeed)
            }
        case .allPages:
            // The side panel on the pages, as Contents opens it on the chapters.
            UserDefaults.standard.set(PanelTab.images.rawValue, forKey: "reader.panel.tab")
            showContents = true
        case .cropMargins:
            guard let pager else { return }
            let on = !pager.cropping
            pager.change { $0.cropMargins = on }
        case .splitPages:
            guard let pager else { return }
            let on = !pager.split
            pager.change { $0.split = on }
        case .matchTheme:
            guard let pager else { return }
            let on = !pager.matchesTheme
            pager.change { $0.matchTheme = on }
        case .direction, .translate, .series:
            // Each is a choice made in its menu in More.
            showMore = true
        case .pageLayout:
            guard let model, model.adaptable else { return }
            let mode: PageLayoutMode = model.adapted ? .original : .adapted
            Task { await model.setLayout(mode) }
        }
    }

    private func perform(_ tap: TapAction) {
        switch tap {
        case .contents: showContents.toggle()
        case .bookmark: model?.toggleBookmark()
        case .nextTheme: perform(.theme)
        case .listen:
            if let narrator = model?.narrator, narrator.speaking { narrator.togglePause() } else { listen() }
        case .controls: chrome = true
        case .previous, .next, .none: break
        }
    }
}

/// Glass for a surface floating over the page that is not itself a button (a scrubber, a caption).
struct GlassBar<S: Shape>: ViewModifier {
    var shape: S
    @Environment(\.inGlassControls) private var onGlass
    @Environment(\.glassShown) private var shown

    func body(content: Content) -> some View {
        #if os(iOS) || os(macOS)
        content
            .opacity(shown ? 1 : 0)
            .modifier(ShownGlass(glass: .regular, shape: shape))
        #else
        if onGlass {
            content
        } else {
            content.glassEffect(.regular, in: shape)
        }
        #endif
    }
}

extension GlassBar where S == Capsule {
    init() { shape = Capsule() }
}

/// The mark of a bookmarked screen: a ribbon hanging from the top edge of the page.
struct BookmarkRibbon: View {
    var color: Color
    @Environment(\.readerTopInset) private var topInset

    var body: some View {
        Ribbon().fill(color).frame(width: 14, height: topInset + 12)
            .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
            .accessibilityHidden(true)
    }
}

/// First page of a book that was never opened: the cover, then reading starts.
struct CoverPage: View {
    let book: Book
    let chapters: Int
    let start: () -> Void
    #if os(tvOS)
    @FocusState private var startFocused: Bool
    #endif

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                // Half the width of the screen, never taller than half its height.
                CoverView(book: book, showsRibbon: false)
                    .containerRelativeFrame([.horizontal, .vertical]) { length, axis in length * (axis == .horizontal ? 0.5 : 0.45) }
                VStack(spacing: 6) {
                    Text(book.title).font(.system(.title, design: book.titleDesign).weight(.semibold)).multilineTextAlignment(.center)
                    if !book.author.isEmpty { Text(book.author).font(.title3).foregroundStyle(.secondary) }
                    Text(book.files.count > 1 ? "\(chapters) chapters in \(book.files.count) files" : "\(chapters) chapters")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.top, 4)
                }
                Button("Start reading", action: start).primaryActionStyle().controlSize(.large)
                    #if os(tvOS)
                    .focused($startFocused)
                    .frame(maxWidth: .infinity)
                    .focusSection()
                    .defaultFocus($startFocused, true)
                    #endif
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }
}

#if os(iOS) || os(visionOS)
/// The way back to the shelf while the controls are away: a target where "‹" stands in the bar, that shows nothing
/// over the text. A tap there goes back, as on "‹" itself, instead of turning the page under it.
struct HiddenBackButton: View {
    /// Where a tap goes back, in the window's coordinates (`BackButtonProbe`); zero until "‹" was seen.
    let back: CGRect
    let close: () -> Void

    var body: some View {
        if back.width > 0 {
            // Exactly where "‹" was, from the window's edge on its side to a little past it and from the window's
            // top (the status bar's place, hidden with the bar) to its foot: a reader who reaches for "‹" a moment
            // after the bar went finds it there, on every iPhone, iPad and open foldable alike.
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                    .modifier(BackTarget(close: close))
                    .frame(width: back.width, height: back.height)
                    .offset(x: back.minX - origin.x, y: back.minY - origin.y)
            }
            // The frame is in the window's own left-to-right terms; mirrored for Arabic or Hebrew, the target would
            // stretch from the left over the whole top band, where "‹" stands at the right.
            .environment(\.layoutDirection, .leftToRight)
        } else {
            // Not seen yet: where the bar's first button stands, the system's margin from the leading edge.
            Color.clear
                .controlTarget()
                // Only the target itself: clear colour takes all the room it is offered, and over the whole page it
                // took every tap meant for the text (the middle no longer brought the controls back).
                .fixedSize()
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
                .padding(.horizontal)
                .modifier(BackTarget(close: close))
        }
    }
}

/// The hidden "‹" as VoiceOver and the tests know it: the button that goes back to the library.
private struct BackTarget: ViewModifier {
    let close: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement()
            .accessibilityLabel("Library")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
            .accessibilityIdentifier("reader.hiddenBack")
    }
}
#endif

#if os(tvOS)
/// Opaque controls stay legible over print and artwork in every reading theme.
private struct TVReaderControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .modifier(Appearance(pressed: configuration.isPressed))
    }

    private struct Appearance: ViewModifier {
        let pressed: Bool
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            content
                .foregroundStyle(focused ? Color.black : .white)
                .background(focused ? Color.white : Color(white: 0.16), in: .rect(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.35), lineWidth: 1) }
                .scaleEffect(focused && !pressed && !reduceMotion ? 1.06 : 1)
        }
    }
}

/// Listen from the page, controls or a sheet with the remote's Play/Pause button.
struct TVPlaybackRemote: UIViewRepresentable {
    let playPause: () -> Void

    func makeUIView(context: Context) -> Bridge {
        let view = Bridge()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Bridge, context: Context) {
        view.playPause = playPause
    }

    final class Bridge: UIView, UIGestureRecognizerDelegate {
        var playPause: () -> Void = {}

        /// Catches Play/Pause anywhere in the window while the book is open.
        private lazy var player: UITapGestureRecognizer = {
            let player = UITapGestureRecognizer(target: self, action: #selector(played))
            player.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            player.allowedTouchTypes = []
            player.delegate = self
            return player
        }()

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if player.view !== newWindow { player.view?.removeGestureRecognizer(player) }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window, player.view !== window { window.addGestureRecognizer(player) }
        }

        @objc private func played() {
            playPause()
        }

        /// Play/Pause is the voice's unless a text field, the keyboard or an alert has the focus: typing uses it, and
        /// an alert stands over everything until it is answered.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
            guard recognizer === player, let window else { return true }
            if let top = Self.topmost(window.rootViewController), top is UIAlertController { return false }
            // The keyboard is up for a field: its keys have the focus and the field takes the typing.
            if Self.typing(in: window) { return false }
            guard let focused = window.windowScene?.focusSystem?.focusedItem as? UIView else { return true }
            var view: UIView? = focused
            while let current = view {
                if current is UITextField || current is UITextView || current is UISearchBar { return false }
                view = current.superview
            }
            var responder: UIResponder? = focused
            while let current = responder {
                if current is UIAlertController || current is UISearchController { return false }
                responder = current.next
            }
            return true
        }

        /// A field in `view` or under it takes typed text now: the keyboard is up for it.
        private static func typing(in view: UIView) -> Bool {
            if view.isFirstResponder, view is UITextInput { return true }
            return view.subviews.contains { typing(in: $0) }
        }

        /// The controller presented last over `root`, or `root` when none is.
        private static func topmost(_ root: UIViewController?) -> UIViewController? {
            var top = root
            while let presented = top?.presentedViewController { top = presented }
            return top
        }

    }
}
#endif

#if os(iOS)
/// Finds where "‹" stands in the reader's navigation bar while the bar is shown, in the window's coordinates, for
/// `HiddenBackButton` and the band of the hidden top bar. A bar item is drawn by the bar, not in a SwiftUI space
/// that knows the window, so the bar itself is asked: the item named "Library" in it, or else a 44-point square at
/// the bar's leading margin, centred on the bar. It reports the target of a tap that goes back, grown from "‹" to the
/// window's top and to the window's edge on its side.
struct BackButtonProbe: UIViewRepresentable {
    /// The bar is shown: frames read while it is away are not taken.
    let shown: Bool
    /// "‹" stands in this bar (not in the side column of a shut foldable): its target is looked for and reported.
    var findsBack = true
    /// Told where the bar's foot stands in the window, for the band of the hidden top bar.
    var foot: ((CGFloat) -> Void)? = nil
    let report: (CGRect) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.shown = shown
        view.findsBack = findsBack
        view.foot = foot
        view.report = report
        guard shown else { return }
        // The bar has come back: its items are laid out by the next turn of the run loop, and once more after
        // its animation.
        DispatchQueue.main.async { view.send() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { view.send() }
    }

    final class Probe: UIView {
        var shown = false
        var findsBack = true
        var foot: ((CGFloat) -> Void)?
        var report: ((CGRect) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            send()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            send()
        }

        func send() {
            guard shown, let window, let bar = navigationBar(), !bar.isHidden, bar.window === window else { return }
            let barFrame = bar.convert(bar.bounds, to: window)
            guard barFrame.height > 0, barFrame.maxY > 0 else { return }
            foot?(barFrame.maxY)
            guard findsBack else { return }
            let name = String(localized: "Library")
            let found = Self.views(in: bar).first { $0.accessibilityLabel == name && !$0.isHidden && $0.bounds.width > 0 }
            let rightToLeft = bar.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let margin = bar.directionalLayoutMargins.leading
            let frame = found.map { $0.convert($0.bounds, to: window) }
                ?? CGRect(x: rightToLeft ? barFrame.maxX - margin - 44 : barFrame.minX + margin,
                          y: barFrame.midY - 22, width: 44, height: 44)
            guard frame.minY >= 0, frame.maxY <= barFrame.maxY + 1 else { return }
            // From the window's top to a little under "‹", and from the window's edge on its side (the right one
            // for Arabic or Hebrew) to a little past it: never over the middle of the top band.
            let room = max(6, (44 - frame.width) / 2)
            let width = window.bounds.width
            let target = frame.midX < width / 2
                ? CGRect(x: 0, y: 0, width: frame.maxX + room, height: frame.maxY + 4)
                : CGRect(x: frame.minX - room, y: 0, width: width - (frame.minX - room), height: frame.maxY + 4)
            report?(target)
        }

        /// The navigation bar of the stack the reader is pushed on.
        private func navigationBar() -> UINavigationBar? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController, let navigation = controller.navigationController {
                    return navigation.navigationBar
                }
                responder = next
            }
            return nil
        }

        private static func views(in view: UIView) -> [UIView] {
            view.subviews.flatMap { [$0] + views(in: $0) }
        }
    }
}
#endif

/// The ring that fills while the page is pulled past its edge.
struct PullHint: View {
    let text: LocalizedStringKey
    let progress: CGFloat
    let up: Bool

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 2)
                Circle().trim(from: 0, to: min(max(progress, 0), 1)).stroke(.tint, style: .init(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: up ? "chevron.down" : "chevron.up").font(.caption2.weight(.bold))
                    .foregroundStyle(progress >= 1 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .scaledFrame(width: 22, height: 22, relativeTo: .footnote)
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .opacity(up ? 1 : min(1, 0.25 + progress))
    }
}

/// A picture alone on a page. It is decoded at the size it is shown at, away from the main thread, and kept in the
/// shared picture cache; a page drawn for a turning sheet takes it from there.
struct BookImage: View {
    let picture: BookPicture.Ref
    /// The text block the picture is fitted into.
    let fit: CGSize
    /// Line art is drawn in the ink of the page, its shape kept by its alpha.
    var tint: Color? = nil
    @Environment(\.displayScale) private var scale
    @State private var decoded: CGImage?
    /// Counts the memory warnings seen, so a picture let go is decoded again.
    @State private var purges = 0

    private struct Wanted: Hashable {
        var frame: CGSize
        var scale: CGFloat
        var purges: Int
    }

    var body: some View {
        let frame = Self.frame(of: picture, in: fit)
        let shown = decoded ?? picture.cachedImage(frame: frame, scale: scale)
        ZStack {
            if let shown {
                if let tint {
                    Image(decorative: shown, scale: 1).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(tint)
                        .frame(maxWidth: picture.size?.width ?? CGFloat(shown.width), alignment: .center)
                } else {
                    Image(decorative: shown, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: picture.size?.width ?? CGFloat(shown.width), alignment: .center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: Wanted(frame: frame, scale: scale, purges: purges)) {
            if let known = picture.cachedImage(frame: frame, scale: scale) {
                decoded = known
                return
            }
            decoded = nil
            let image = await Self.decode(picture, frame: frame, scale: scale)
            if !Task.isCancelled { decoded = image }
        }
        .onReceive(NotificationCenter.default.publisher(for: MemoryPressure.purged)) { _ in
            decoded = nil
            purges += 1
        }
    }

    /// The size a picture is shown at on a page: its own size, made smaller to fit the text block.
    nonisolated static func frame(of picture: BookPicture.Ref, in fit: CGSize) -> CGSize {
        guard let size = picture.size, size.width > 0, size.height > 0 else { return fit }
        let scale = min(1, fit.width / size.width, fit.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    @concurrent
    nonisolated static func decode(_ picture: BookPicture.Ref, frame: CGSize, scale: CGFloat) async -> CGImage? {
        picture.image(frame: frame, scale: scale)
    }
}

/// The quiet line under the text: chapter, place, clock, battery. Each part can be switched off in Settings.
struct StatusLine: View {
    /// The height of the line at the standard text size; it grows with the text size.
    static let height: CGFloat = 28

    let model: ReaderModel
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let items = settings.statusLine
        let theme = settings.readerTheme
        if !items.isEmpty {
            HStack(spacing: 14) {
                if items.contains(.chapter) { Text(model.chapterTitle).lineLimit(1) }
                Spacer(minLength: 0)
                if items.contains(.chapterNumber) { Text("\(model.chapter + 1) of \(model.chapters.count)") }
                // The page shown, while the text turns as pages: of the whole book once the page index has every chapter.
                if items.contains(.page), let page = model.pageLabel {
                    Text(page.text)
                        .accessibilityLabel("Page \(page.number) of \(page.total)")
                        .accessibilityIdentifier("reader.pageNumber")
                }
                if items.contains(.percent) { Text(ReadPercent.text(model.progress)) }
                if items.contains(.battery), let level = Self.battery { Text(level, format: .percent.precision(.fractionLength(0))) }
                if items.contains(.time) {
                    TimelineView(.everyMinute) { context in Text(context.date, format: .dateTime.hour().minute()) }
                }
            }
            .font(.system(size: 11 * AppSettings.distanceScale, weight: .medium)).monospacedDigit()
            .foregroundStyle(theme.ink.opacity(0.5))
            .padding(.horizontal, 22)
            .scaledFrame(height: Self.height, relativeTo: .caption)
            // The share of the book read, as a line that grows from the left: drawn with the percent it shows,
            // never as a mark of its own (Settings › Reading › Status line says what it is).
            .background(alignment: .top) {
                if items.contains(.percent) {
                    GeometryReader { proxy in
                        theme.ink.opacity(0.28).frame(width: proxy.size.width * model.progress, height: 1)
                    }
                }
            }
            .background(theme.paper)
            .accessibilityElement(children: .combine)
        }
    }

    static var battery: Double? {
        #if os(iOS) || os(visionOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? Double(level) : nil
        #elseif os(macOS)
        // A Mac laptop's internal battery; nil on a Mac without one.
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return Double(current) / Double(maximum)
        }
        return nil
        #else
        nil
        #endif
    }
}

/// Scroll numbers kept outside view state so the page is not redrawn on every frame.
final class ScrollMetrics {
    var offset: CGFloat = 0
    var viewport: CGFloat = 0
    var content: CGFloat = 0
    var topInset: CGFloat = 0
    var container: CGSize = .zero
    /// Top of the text column and frame of the turning sheet, both in screen coordinates.
    var columnY: CGFloat = 0
    /// Where the column's marker lies in the scrolling view, the space taps are measured in.
    var columnFrame: CGRect = .zero
    var sheet: CGRect = .zero
}

/// The reader opened at the place another device left.
struct ContinuedNote: Equatable {
    /// The other device.
    var device: String
    /// The chapter and share of the book on screen now, as the footer shows it.
    var place: String
    /// This device's name, for "Go back".
    var backDevice: String
    /// The chapter of this device's saved place, its first words and how long ago it was saved.
    var backPlace: String
    /// This device's saved place, where "Go back" returns.
    var back: ReadingPosition

    init(_ found: ContinuedFrom, progress: Double, book: Book? = nil) {
        device = found.from.name
        place = "\(ReaderView.chapterName(found.from.position, in: book)) · \(ReadPercent.text(progress))"
        backDevice = found.back.name
        let words = ContinuedFrom.firstWords(of: found.back.position)
        let ago = found.back.at.formatted(.relative(presentation: .named))
        backPlace = words.isEmpty
            ? String(localized: "\(ReaderView.chapterName(found.back.position, in: book)) · \(ago)")
            : String(localized: "\(ReaderView.chapterName(found.back.position, in: book)) · “\(words)” · \(ago)")
        back = found.back.position
    }
}

/// "Continued from Mac · Chapter 59 · 39.4%", with "Go back to where you were on iPhone · Chapter 58 · “It was a
/// bright cold day…” · 2 hours ago": a short note at the top that does not stop reading. Names are shown whole.
struct ContinuedBanner: View {
    let note: ContinuedNote
    let goBack: () -> Void
    let dismiss: () -> Void
    #if os(tvOS)
    /// Apple TV: the remote's focus is on Go back while the note is shown, so it can be taken.
    @FocusState private var goBackFocused: Bool
    #endif

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Continued from \(note.device)").font(.subheadline.weight(.semibold))
                    Text(note.place).font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Button(action: goBack) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Go back to where you were on \(note.backDevice)").font(.caption.weight(.semibold))
                        Text(note.backPlace).font(.caption2).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.bordered).controlSize(.small)
                #if os(tvOS)
                .focused($goBackFocused)
                #endif
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: 440)
        // The same glass card as the offer to continue on the shelf; it holds a button, so its glass answers the
        // finger, and it lights in and out as glass does.
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .glassEffectTransition(.materialize)
        .padding(.horizontal, 16)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        #if os(tvOS)
        // Back puts the note away and leaves the page where it is.
        .takesRemote($goBackFocused, back: dismiss)
        #else
        .gesture(DragGesture(minimumDistance: 10).onEnded { value in if value.translation.height < 0 { dismiss() } })
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Go back", goBack)
    }
}

extension ReaderView {
    /// The row of controls hangs in an ornament under the window (visionOS) rather than over the text.
    static var rowInOrnament: Bool {
        #if os(visionOS)
        true
        #else
        false
        #endif
    }

    /// The text of the book is on screen: not its cover, a download, a problem or the wait for it.
    var textShown: Bool {
        fetchProblem == nil && sync?.downloads[bookID] == nil && model?.content != nil && model?.failure == nil && !onCover
    }

    #if os(visionOS)
    /// The bar of the reader on visionOS, in an ornament above the window: the way back, the book's name, Contents
    /// and the bookmark, the same items the bar holds elsewhere.
    var topOrnament: some View {
        HStack(spacing: 12) {
            Button("Library", systemImage: "chevron.backward", action: close).help("Library")
            titleButton.hoverEffect()
            Button("Contents", systemImage: "list.bullet") { showContents.toggle() }.help("Contents")
            bookmarkButton.help(Text(String(localized: "Bookmark")))
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.circle)
        // Glass buttons with white symbols, as the system's own bars have.
        .barTint()
        .disabled(listenLocked)
        .padding(10)
        .glassBackgroundEffect(in: Capsule())
    }
    #endif
}

#if os(visionOS)
/// The reader's bar in an ornament above the window and its row of controls in one under it, both on the window's
/// glass. They come and go with the controls and take no room from the text, so showing them moves nothing. A strip
/// (the voice's, a highlight's, auto-scroll's, search's) hangs where the row does while the row is away.
struct VisionOrnaments<Bar: View, Row: View, Strip: View>: ViewModifier {
    let chrome: Bool
    let showsRow: Bool
    let showsStrip: Bool
    @ViewBuilder let bar: () -> Bar
    @ViewBuilder let row: () -> Row
    @ViewBuilder let strip: () -> Strip

    func body(content: Content) -> some View {
        content
            .ornament(visibility: chrome ? .visible : .hidden, attachmentAnchor: .scene(.top), contentAlignment: .bottom) {
                bar().padding(.bottom, 12)
            }
            .ornament(visibility: chrome && showsRow || showsStrip ? .visible : .hidden, attachmentAnchor: .scene(.bottom),
                      contentAlignment: .top) {
                Group {
                    if chrome && showsRow { row() } else { strip() }
                }
                .padding(.top, 12)
                .environment(\.onOrnament, true)
            }
    }
}
#endif

/// What the reader does beside the scene phases: it saves its place when the screen locks or the Mac goes to sleep
/// with the app in front, and publishes it when a foldable folds or opens; it starts over as not reading when they
/// come back, and offers the book and the place on screen to another device nearby by Handoff. `handoff` is false while sync is off, under the app lock, which
/// keeps the book's title off the other devices' screens, and on a test stand (`StandMode`).
private struct ReaderStopsAndHandoff: ViewModifier {
    let bookID: Book.ID
    let model: ReaderModel?
    let sync: SyncCenter?
    let handoff: Bool
    let updateClock: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .readingStops)) { _ in
                model?.save(.stop)
                updateClock()
            }
            .onReceive(NotificationCenter.default.publisher(for: .readingResumes)) { _ in
                model?.restartReading()
                updateClock()
            }
            // A foldable folded or opened: a stop, and the place goes out now.
            .onChange(of: DeviceShape.shared.posture) { _, _ in
                model?.save(.stop)
                sync?.readingStopped(bookID)
            }
            .userActivity(SyncCenter.readingActivityType, isActive: model?.content != nil && handoff) { activity in
                guard let model, let found = sync?.activityInfo(for: bookID, at: model.storedHere) else { return }
                activity.title = found.title
                activity.userInfo = found.info
                activity.requiredUserInfoKeys = ReadingActivity.requiredKeys
                activity.targetContentIdentifier = bookID.uuidString
                activity.isEligibleForHandoff = true
                activity.isEligibleForSearch = false
            }
    }
}

extension View {
    /// An item of the reader's window bar: its symbol in the accent (`barTint`). On the Mac only the symbol, as in the
    /// Mac's own apps; its name shows as the pointer rests on it (`help`). "Button labels" names the row along the
    /// bottom, where there is room under each symbol.
    @ViewBuilder
    func readerBarItem() -> some View {
        #if os(macOS)
        barTint().labelStyle(.iconOnly)
        #else
        barTint()
        #endif
    }
}

#if os(tvOS)
/// The symbol of a button of Apple TV's bar, which shows its symbol alone. The bar reads a button's name from the
/// picture, so the name travels with the picture; VoiceOver says it, not the symbol's own description.
struct TVBarSymbol: View {
    let symbol: String
    let name: String
    @Environment(\.displayScale) private var displayScale

    init(_ symbol: String, name: String) {
        self.symbol = symbol
        self.name = name
    }

    var body: some View {
        if let picture = Self.picture(symbol, name: name, scale: displayScale) {
            Image(uiImage: picture)
        } else {
            Image(systemName: symbol).accessibilityLabel(name)
        }
    }

    /// The bar draws a symbol image at its own small symbol size, a speck from across the room, whatever the image
    /// asks for. A picture drawn from the symbol keeps its size: the bar's large title text size, at a weight that
    /// reads on the glass from the sofa. It stays a template, so the bar colours it as its own buttons: white on the
    /// glass, dark on the lifted button that has the focus.
    private static func picture(_ symbol: String, name: String, scale: CGFloat) -> UIImage? {
        let size = UIFont.preferredFont(forTextStyle: .title3).pointSize
        let configuration = UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        guard let image = UIImage(systemName: symbol, withConfiguration: configuration) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let flat = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
            .withRenderingMode(.alwaysTemplate)
        flat.accessibilityLabel = name
        return flat
    }
}
#endif

/// The control a sheet of the reader grows out of (`zoomSource`).
enum ReaderSheetSource: Hashable {
    case action(ReaderAction)
    case more, note
}

/// Original or Adapted chosen on another device, or text over drawings chosen in Settings: the open book follows.
private struct FollowsPageLayout: ViewModifier {
    let model: ReaderModel?

    func body(content: Content) -> some View {
        content
            .onChange(of: model?.book?.pageSettings?.layout) { Task { await model?.applyLayout() } }
            .onChange(of: PageDefaults.shared.scatteredText) { Task { await model?.applyLayout() } }
    }
}
