import CoreText
import ReaderCore
import ReaderLayout
import SwiftUI

/// One chapter as pages. Pull a page by its corner and it bends after the finger like paper; let go and it
/// falls to the other side or back. Taps on the edges and the arrow keys turn pages too.
/// In two columns it shows a spread, a page number under each column. Past the last page the next chapter opens.
struct PagedChapter: View {
    let model: ReaderModel
    /// 1, or 2 for a spread; the reader decides it from the window, where two columns fit.
    let columns: Int
    @Binding var chrome: Bool
    /// Carries out a tap action the page does not handle itself.
    let perform: (TapAction) -> Void
    let finish: () -> Void

    init(model: ReaderModel, columns: Int, chrome: Binding<Bool>, perform: @escaping (TapAction) -> Void,
         finish: @escaping () -> Void) {
        self.model = model
        self.columns = columns
        _chrome = chrome
        self.perform = perform
        self.finish = finish
        // A turn that crossed into this chapter handed over its pages, cut already: they show from the first frame,
        // and the chapter is cut again for its place behind them.
        if let crossing = model.crossingPages, crossing.chapter == model.chapter, !crossing.pages.pages.isEmpty {
            let last = crossing.pages.pages.count - 1
            _pages = State(initialValue: crossing.pages.pages)
            _shownCut = State(initialValue: crossing.pages)
            _shownSpread = State(initialValue: crossing.spread)
            _index = State(initialValue: crossing.atEnd ? (crossing.spread ? last / 2 * 2 : last) : 0)
        }
    }

    @Environment(AppSettings.self) private var settings
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The strip kept clear at the top of this reader's window.
    @Environment(\.readerTopInset) private var topInset
    /// Where the bars stand while they are away: a tap there brings them back.
    @Environment(\.readerHiddenBars) private var hiddenBars
    /// The side panel is over the text: keys go to it, not to the pages.
    @Environment(\.readerPanelOpen) private var panelOpen
    #if os(tvOS)
    @Environment(\.remote) private var remote
    #endif
    /// The fold of an open foldable: a spread is split at it.
    @Environment(\.readerFold) private var fold
    /// The window's settled geometry: while a resize settles the pages on screen stay as they are.
    @Environment(\.windowGeometry) private var geometry
    /// The size this view has now; the pages follow it once the window's geometry is committed.
    @State private var liveSize: CGSize = .zero
    /// A size settled while a page is turning waits for the turn to land, then lays the pages out once.
    @State private var turnGate = TurnGate<CGSize>()
    /// The voice's page following, held while the pages are cut or a page turns.
    @State private var follows = FollowQueue<Int>()
    @State private var pages: [BookPage] = []
    /// The pages on screen with the column they were cut from: where a place is found.
    @State private var shownCut = ChapterPages()
    /// The pages of the chapters before and after, so a turn across the end of a chapter shows the next page
    /// under the sheet like any other turn.
    @State private var previousCut = ChapterPages()
    @State private var nextCut = ChapterPages()
    private var previousPages: [BookPage] { previousCut.pages }
    private var nextPages: [BookPage] { nextCut.pages }
    /// Pictures of pages for the backs of turning sheets in a spread, made ahead of the turn.
    @State private var prints: [Int: Image] = [:]
    @State private var index = 0
    /// Whether the pages on screen were cut as a spread. It changes with the pages, never before them, so a page
    /// cut for one column is never drawn as half of a spread.
    @State private var shownSpread = false
    @State private var curl: Curl?
    /// What the drag in progress is for, decided once when it has moved far enough; it resets when the drag ends
    /// or is cancelled, so nothing is left latched for the next one.
    @GestureState private var dragIntent: PanIntent = .undecided
    @State private var busy = false
    @State private var area: CGSize = .zero
    /// The page size and the look of the text the pages were cut for.
    @State private var laidOut: (size: CGSize, typography: Typography)?
    /// When a finger last rested on the text to highlight it; the tap that ends that press is not a tap.
    @State private var heldAt = Date.distantPast
    /// True from the moment a press is long enough to highlight until the highlight is made or the tap is dropped.
    @State private var holding = false
    /// Incremented when a page turn settles or a relayout cancels one in flight.
    @State private var turnGeneration = 0
    /// Two fingers on a trackpad or a wheel over the pages: a scroll along the text turns the page once.
    @State private var pointer = PointerScroll(scrollFlips: true)
    /// The neighbouring chapters being cut, cancelled when a newer layout starts.
    @State private var neighbours: Task<Void, Never>?
    /// The neighbouring chapters were cut, or are being cut, for the pages on screen.
    @State private var neighboursCut = false
    /// The pages kept laid out: the one shown and one on each side (`PageWindow`).
    @State private var window = PageWindow()
    @Environment(\.displayScale) private var displayScale
    /// For a test run: whether pages are being cut, and how many layouts have landed.
    @State private var laying = false
    @State private var layouts = 0
    /// Bumped when a line shaped from a stored table failed its check: the chapter is laid out again by a search.
    @State private var relayout = 0
    /// The book's pages numbered for the page height and columns on screen, and what they were numbered for.
    @State private var numbering: (key: NumberingKey, pages: BookPages)?

    private struct NumberingKey: Equatable {
        var generation: Int
        var width: CGFloat
        var heightQ: Int
        var spread: Bool
    }

    typealias Curl = TurnState

    private struct LayoutKey: Hashable {
        var size: CGSize
        var fontSize: Double
        var text: TextStyle
        var theme: ReaderTheme
        var scheme: ColorScheme
        var spread: Bool
        /// The window's first geometry is committed: until then nothing is cut, so the first cut is the final one.
        var committed: Bool
        var relayout: Int
    }

    /// The margins and columns of this window's situation.
    private var profile: LayoutProfile { geometry?.profile(settings) ?? settings.profile }

    /// The spread the pages are to be cut for.
    private var wantsSpread: Bool { columns == 2 }
    /// The pages on screen are a spread.
    private var spread: Bool { shownSpread }
    private var step: Int { spread ? 2 : 1 }
    /// The text area for `columns` by the reader's one layout, the one the pictures of the open page are cut by too:
    /// the border of this window's situation, widened evenly where a line would run longer than its line length
    ///, the width floored to the step.
    private func layoutPlan(columns: Int) -> ReaderGeometry.Plan {
        ReaderGeometry.plan(settings.geometryInputs(size: area, profile: profile, columns: columns, exact: true, fold: fold))
    }
    /// Where the columns of the pages on screen lie, inside the border the reader chose.
    private var plan: ColumnPlan { layoutPlan(columns: spread ? 2 : 1).columns }
    /// The text block the next pages are cut for.
    private var wantedTextSize: CGSize { layoutPlan(columns: columns).textSize }
    /// The window's first geometry is in (or the view has no window geometry to wait for).
    private var committed: Bool { geometry == nil || geometry?.key != nil }
    /// Where the first page starts across the area: off zero only for a spread split at a fold off the area's centre.
    private var pageOrigin: CGFloat { plan.pageOrigin }
    private var pageSize: CGSize { plan.pageSize }
    private var textSize: CGSize { plan.textSize }

    /// How far the text block of a page sits from the centre of the page: an uneven border, and in a spread the
    /// outer margin on one side and half the gutter on the other.
    private func textShift(ofPage at: Int) -> CGSize { plan.shift(column: plan.column(ofPage: at)) }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // The pages lying flat. During a turn they are the ones the moving sheet uncovers.
                HStack(spacing: 0) {
                    if spread {
                        face(curl.map { $0.direction > 0 ? index : index - 2 } ?? index)
                        face(curl.map { $0.direction > 0 ? index + 3 : index + 1 } ?? index + 1)
                    } else {
                        face(curl.map { $0.direction > 0 ? index + 1 : index } ?? index)
                    }
                }
                // One column and two fade into each other when the reader switches.
                .id(spread)
                .transition(.opacity)
                .offset(x: pageOrigin)
                if spread {
                    Palette.line.frame(width: 1, height: area.height).offset(x: plan.spine).transition(.opacity)
                }
                // The sheet is there at once: the first turn also puts the controls away, and the reader's animation
                // of that would fade the sheet in over the page it uncovers.
                if let curl { turning(curl).offset(x: pageOrigin).transition(.identity) }
                // The paragraph a jump landed on lifts once the pages lie still.
                if curl == nil, !busy, !laying, laidOut != nil, let lift = model.lift { liftPlates(lift) }
            }
            .frame(width: area.width, height: area.height, alignment: .topLeading)
            .clipped()
            .readerTestArea(settled: !laying && !busy && curl == nil, generation: layouts)
            .modifier(ReaderTestLines { testMarks })
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
            .contentShape(Rectangle())
            // While the voice holds the text only the voice turns the page. Apple TV has no touches on the screen:
            // the remote turns the pages and brings up the controls (`readerFocus`).
            #if !os(tvOS)
            .gesture(drag, isEnabled: !model.voiceHoldsText(settings))
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                // While the controls are on screen, any tap just puts them away. A Mac window keeps its toolbar,
                // and visionOS hangs the controls outside the window, so there a click or a pinch always does what
                // its zone says.
                #if os(iOS)
                if chrome { chrome = false; return }
                #endif
                if model.listenLocked { return }
                #if os(iOS)
                // Where a bar stood before it stepped aside, a tap brings the controls back rather than moving the
                // text: the reader reached for a button there.
                if hiddenBars.holds(tap.location, from: proxy.frame(in: .global).origin) { chrome = true; return }
                #endif
                if model.voiceHoldsText(settings) {
                    voiceTapped(at: tap.location, in: proxy.size)
                    return
                }
                if textTapped(at: tap.location, in: proxy.size) { return }
                // A tap on the page stops auto-scroll and does nothing else.
                if model.autoSpeed > 0 { model.autoSpeed = 0; return }
                switch settings.tapZones.action(at: tap.location, in: proxy.size) {
                case .previous: model.readerMoved(); go(-1)
                case .next: model.readerMoved(); go(1)
                // On the Mac a click elsewhere does what its zone says, so the middle both shows and hides the
                // row of controls; on a touch screen the controls are away here, so it shows them.
                case .controls: chrome.toggle()
                case let other: perform(other)
                }
            })
            #endif
            .onHold(began: { holding = true }) { point in held(at: point, in: proxy.size) }
            // The page area never depends on the navigation bar, so showing the controls does not reflow the text.
            // While the window's size is settling the page on screen stays as it is (clipped or on more paper);
            // the commit lays the pages out once, the place unchanged.
            .onChange(of: proxy.size, initial: true) { _, new in
                liveSize = new
                followSize(settled: area == .zero)
            }
            .onChange(of: geometry?.generation) { followSize(settled: true) }
            .onChange(of: geometry?.isPending) { followSize(settled: false) }
            .onChange(of: topInset) { followSize(settled: true) }
            .onChange(of: busy || curl != nil) { _, turning in
                if let held = turnGate.setTurning(turning), area != held { area = held }
            }
            .task(id: LayoutKey(size: wantedTextSize, fontSize: settings.shownFontSize, text: settings.text, theme: settings.readerTheme,
                                scheme: environment.colorScheme, spread: wantsSpread, committed: committed, relayout: relayout)) {
                await layout()
            }
            // A neighbouring chapter was read: its pages are cut once the reader is near that end.
            .onChange(of: model.cacheToken) { layoutNeighboursIfNear(again: true) }
            .onChange(of: index) { indexChanged() }
            // The voice's page following waits while the pages are cut or a page turns, then the newest applies once
            //.
            .onChange(of: model.followToken) { _, token in if follows.offer(token) != nil { followVoice() } }
            .onChange(of: busy || curl != nil || laying || pages.isEmpty, initial: true) { _, held in
                if follows.setBusy(held) != nil { followVoice() }
            }
            #if os(tvOS)
            .onChange(of: remoteTurnHeld, initial: true) { _, held in
                guard !held, let direction = remote.pendingTurn.wrappedValue else { return }
                remote.pendingTurn.wrappedValue = nil
                if remote.textBare, !model.voiceHoldsText(settings) { go(direction) }
            }
            #endif
            // A jump within this chapter: the pages on screen stay, only the page shown changes.
            .onChange(of: model.placeToken) { showPlace() }
            // The voice taking the text in the middle of a drag (play from the headphones, the watch, the lock
            // screen) ends the drag without its release: the sheet half turned goes back, so the voice can turn.
            .onChange(of: model.voiceHoldsText(settings)) { _, held in
                if held, !busy, let curl { settle(curl, complete: false) }
            }
            // Every turn, by hand or by itself, starts the wait for the next one again.
            .task(id: [model.autoSpeed, index]) { await turnByItself() }
            // The backs of the turning sheets are pictures; they are made again with the new colours.
            .onChange(of: paint) {
                prints = [:]
                printBacks()
            }
            #if DEBUG
            .task(id: laidOut != nil) { await filmTurns() }
            #endif
        }
        // A spread carries a footer under each column in place of the reader's status line.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if columns == 2, area.width > 0 {
                let numbers = spreadNumbers
                ColumnFooters(model: model, plan: layoutPlan(columns: 2).columns, numbers: numbers.numbers, count: numbers.count)
            }
        }
        #if os(iOS) || os(visionOS)
        // Pages stay put when the controls appear: the glass bar floats over the page.
        .ignoresSafeArea(.container, edges: .top)
        #endif
        .background(settings.readerTheme.paper)
        // The page index handed over every chapter's table: the pages are numbered for the whole book.
        .onChange(of: model.bookTablesGeneration) { showPageLabel() }
        // The window's provisional commit turned final with nothing to cut again: the chapter on screen goes to the page
        // index now, to be stored and pinned for this window.
        .onChange(of: geometry?.settledWithoutChange) { tellIndex() }
        .onDisappear { model.pageLabel = nil }
        .readerFocus(model: model) { carryOut($0) }
        // Two fingers on a trackpad and a mouse wheel take the page the way a finger does.
        #if os(macOS)
        .background {
            ScrollWheelCatcher { delta, phase in
                guard !panelOpen else { return false }
                // While the voice holds the text the wheel is taken and does nothing.
                guard !model.voiceHoldsText(settings) else { return true }
                let mapped: PointerScroll.Phase = switch phase {
                case .began: .began
                case .changed: .changed
                case .ended: .ended
                case .momentum: .momentum
                case .notch: .notch
                }
                pointerScrolled(delta, mapped)
                return true
            }
        }
        #elseif os(iOS)
        .gesture(PointerScrollGesture { delta, phase in
            if !panelOpen, !model.voiceHoldsText(settings) { pointerScrolled(delta, phase) }
        })
        #endif
        // While the voice holds the text (or the lock is closed) only the voice turns the page.
        .accessibilityAction(named: "Next page") { if !model.voiceHoldsText(settings) { go(1) } }
        .accessibilityAction(named: "Previous page") { if !model.voiceHoldsText(settings) { go(-1) } }
    }

    /// Takes the size this view has now as the pages' area: at once when `settled` (a commit, the first size, a
    /// new top inset), and otherwise only when the window has no change waiting. A size that comes in the same
    /// pass as the window's own report is looked at once that report is in, so a resize step never slips through.
    private func followSize(settled: Bool) {
        let apply = {
            // The area under the strip kept clear at the top, by the one layout the pictures of the page use too.
            let new = ReaderGeometry.plan(settings.geometryInputs(size: liveSize, topInset: topInset, profile: profile,
                                                                  columns: 1, fold: nil)).area
            // Never under a sheet in flight: the turn lands on the pages it started from.
            guard area != .zero else { area = new; return }
            if let now = turnGate.offer(new), area != now { area = now }
        }
        if settled || geometry == nil { apply(); return }
        Task { @MainActor in
            if geometry?.isPending != true { apply() }
        }
    }

    /// A page by its place in this chapter; places past either end reach into the neighbouring chapters. In a
    /// spread every chapter starts on a new spread.
    /// Tells the book where the screen ends: at the start of the next page in this chapter, or with the chapter.
    private func noteScreenEnd() {
        let next = index + step
        if pages.indices.contains(next) {
            model.noteScreenEnd(block: pages[next].block, offset: pages[next].offset)
        } else {
            model.noteScreenEnd(block: .max, offset: 0)
        }
    }

    private func page(_ at: Int) -> BookPage? {
        if pages.indices.contains(at) { return pages[at] }
        if at >= pages.count {
            let start = spread ? pages.count + pages.count % 2 : pages.count
            return nextPages[safe: at - start]
        }
        let end = spread ? previousPages.count + previousPages.count % 2 : previousPages.count
        return previousPages[safe: end + at]
    }

    /// Pages of this chapter that carry its text or pictures; the closing page of the book is not counted.
    private var pageCount: Int {
        var count = pages.count
        while count > 0, case .end = pages[count - 1].kind { count -= 1 }
        return count
    }

    /// The book's pages numbered for the pages on screen, when the page index has every chapter's table at this width
    /// and look and the chapter on screen is cut from the same table; nil until then (the chapter numbers its own).
    private func bookPages() -> BookPages? {
        guard let tables = model.bookTables, !pages.isEmpty, let column = shownCut.column,
              tables.fit(width: column.width, typography: column.typography),
              tables.tables.indices.contains(model.chapter), tables.tables[model.chapter] == column.table else { return nil }
        let key = NumberingKey(generation: model.bookTablesGeneration, width: column.width,
                               heightQ: LineTable.quantise(height: textSize.height), spread: spread)
        if let numbering, numbering.key == key { return numbering.pages }
        let made = BookPages(tables: tables.tables, heightQ: key.heightQ, spread: spread)
        // Made while the view is drawn: kept for the next look once this pass is over.
        Task { @MainActor in numbering = (key, made) }
        return made
    }

    /// A page's number: of the whole book when it is known, else within the chapter; nil for a blank or closing page.
    private func number(ofPage at: Int, in book: BookPages?) -> Int? {
        guard pages.indices.contains(at) else { return nil }
        let id = pages[at].id
        if let book { return book.number(ofPage: id, in: shownCut.cut, chapter: model.chapter) }
        return BookPages.number(ofPage: id, in: shownCut.cut)
    }

    /// The numbers under the two columns of a spread and the count they are out of: the whole book's once the index has
    /// it, the chapter's until then.
    private var spreadNumbers: (numbers: [Int?], count: Int) {
        guard spread else { return ([nil, nil], pageCount) }
        guard let book = bookPages() else { return (ColumnNumbers.numbers(at: index, columns: 2, count: pageCount), pageCount) }
        return ([number(ofPage: index, in: book), number(ofPage: index + 1, in: book)], book.total)
    }

    /// Another page is shown: the neighbours are cut when near, the window of pages moved, the lines shaped so far
    /// checked, and the page number told.
    private func indexChanged() {
        layoutNeighboursIfNear()
        moveWindow()
        checkShapedLines()
        showPageLabel()
    }

    /// Tells the status line the number of the page shown (one column).
    private func showPageLabel() {
        guard !pages.isEmpty, pages.indices.contains(index) else {
            model.pageLabel = nil
            return
        }
        let book = bookPages()
        let label = number(ofPage: index, in: book).map {
            PageLabel(number: $0, total: book?.total ?? BookPages.count(shownCut.cut), bookWide: book != nil)
        }
        if model.pageLabel != label { model.pageLabel = label }
    }

    /// The window of pages follows the page shown: the page (in two columns, the spread) back and forward are laid out
    /// away from the main thread, so a turn shows a page already laid out, and a page that fell out of the window lets
    /// go of its lines. A run of fast turns cancels the layouts it left behind.
    private func moveWindow() {
        guard !pages.isEmpty else { return }
        var near: [Int: BookPage] = [:]
        for place in PageWindow.places(around: index, step: step) {
            if let page = page(place) { near[place] = page }
        }
        let held = near
        window.show(index, step: step, exists: { held[$0] != nil },
                    load: { place in if let page = held[place] { Self.shape([page]) } },
                    drop: { place in page(place).map(Self.release) })
    }

    /// Lets go of a page's lines: it left the window.
    nonisolated private static func release(_ page: BookPage) {
        if case .text(let lines) = page.kind { lines.forget() }
    }

    /// A line shaped from the stored table was not what the table says: the table goes and the chapter is laid out
    /// again by a search, the place unchanged.
    private func checkShapedLines() {
        guard let column = shownCut.column, column.isGiven, column.checkFailed else { return }
        dropTable(chapter: model.chapter, width: column.width, typography: column.typography)
        relayout += 1
    }

    private func dropTable(chapter: Int, width: CGFloat, typography: Typography) {
        LineIndex.shared.checkFailed(model, width: width, typography: typography)
        model.columns.remove(ChapterColumnKey(chapter: chapter, width: width, typography: typography))
        model.shelf.tables.remove(ChapterTableKey(chapter: chapter, width: width, typography: typography))
    }

    /// A chapter's stored table from the page index, asked for only when nothing kept in memory serves this width and
    /// look already.
    private func storedTable(chapter: Int, blocks: [Block], width: CGFloat, typography: Typography) async -> LineTable? {
        if model.columns.contains(ChapterColumnKey(chapter: chapter, width: width, typography: typography))
            || model.shelf.tables.contains(ChapterTableKey(chapter: chapter, width: width, typography: typography)) { return nil }
        return await LineIndex.shared.storedTable(model, chapter: chapter, blocks: blocks, width: width, typography: typography)
    }

    /// Shapes the lines of pages now, on the calling thread.
    nonisolated private static func shape(_ pages: [BookPage]) {
        for page in pages {
            if case .text(let lines) = page.kind { _ = lines.all }
        }
    }

    @concurrent
    nonisolated private static func preshape(_ pages: [BookPage]) async { shape(pages) }

    private func face(_ at: Int) -> some View {
        PageFace(page: page(at), textSize: textSize, paper: settings.readerTheme.paper, shift: textShift(ofPage: at), paint: paint,
                 ink: settings.readerTheme.ink.resolve(in: environment).cgColor, finish: finish)
            .frame(width: pageSize.width, height: pageSize.height)
    }

    /// The paragraph a jump landed on, lifted where it stands on the pages shown: on each page of a spread that
    /// holds some of its lines. Each plate stays on its own page (clear of the spine and the screen's edges) and
    /// off the neighbouring paragraphs.
    @ViewBuilder
    private func liftPlates(_ lift: ParagraphLift) -> some View {
        ForEach(0..<(spread ? 2 : 1), id: \.self) { column in
            if let page = page(index + column), page.chapter == lift.chapter, case .text(let lines) = page.kind {
                let set = lines.lazy.map {
                    ParagraphBand.Line(top: $0.top, bottom: $0.bottom, firstBlock: $0.source.firstBlock, lastBlock: $0.source.lastBlock)
                }
                if let band = ParagraphBand.band(of: lift.block, in: set) {
                    let room = ParagraphBand.room(of: lift.block, in: set)
                    let shift = textShift(ofPage: index + column)
                    let pageX = pageOrigin + CGFloat(column) * pageSize.width
                    let text = CGPoint(x: pageX + (pageSize.width - textSize.width) / 2 + shift.width,
                                       y: (pageSize.height - textSize.height) / 2 + shift.height)
                    // In a spread the spine line stands on the second page's first point: that page's plate starts past it.
                    let spine: CGFloat = column == 1 ? 1 : 0
                    let onPage = CGRect(x: pageX + spine, y: 0, width: pageSize.width - spine, height: pageSize.height)
                    let between = CGRect(x: onPage.minX, y: text.y + room.lowerBound, width: onPage.width,
                                         height: room.upperBound - room.lowerBound)
                    ParagraphLiftPlate(lift: lift,
                                       band: CGRect(x: text.x, y: text.y + band.lowerBound, width: textSize.width,
                                                    height: band.upperBound - band.lowerBound),
                                       inset: ParagraphLift.inset(fontSize: settings.shownFontSize),
                                       bounds: onPage.intersection(between),
                                       paper: settings.readerTheme.paper, tint: settings.accent.tint, model: model) { plate in
                        PageFace(page: page, textSize: textSize, paper: .clear, shift: shift, paint: paint,
                                 ink: settings.readerTheme.ink.resolve(in: environment).cgColor, finish: finish)
                            .frame(width: pageSize.width, height: pageSize.height)
                            .offset(x: pageX - plate.minX, y: -plate.minY)
                            .frame(width: plate.width, height: plate.height, alignment: .topLeading)
                            .clipped()
                    }
                }
            }
        }
    }

    /// For a test run: the lines of the pages lying flat, placed from the top left of the page area.
    private var testMarks: [ReaderTestLines.Mark] {
        guard curl == nil else { return [] }
        var marks: [ReaderTestLines.Mark] = []
        for column in 0..<(spread ? 2 : 1) {
            guard let page = page(index + column), case .text(let lines) = page.kind else { continue }
            let shift = textShift(ofPage: index + column)
            let origin = CGPoint(x: pageOrigin + CGFloat(column) * pageSize.width + (pageSize.width - textSize.width) / 2 + shift.width,
                                 y: (pageSize.height - textSize.height) / 2 + shift.height)
            for line in lines {
                let width = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
                let frame = CGRect(x: origin.x + line.x, y: origin.y + line.top, width: width,
                                   height: line.baseline + line.source.descent - line.top)
                marks.append(line.source.testMark(id: marks.count, chapter: page.chapter, frame: frame))
            }
        }
        return marks
    }

    private var paint: MarkPaint {
        model.markPaint(settings: settings, in: environment)
    }

    /// Turns to the page where the voice is: the next one with a turn, any other at once, or another chapter.
    private func followVoice() {
        let place = model.followPlace
        guard !busy, curl == nil else { return }
        guard place.chapter == model.chapter, !pages.isEmpty else {
            Task { await model.show(place.chapter, at: .saved(ReadingPosition(chapter: place.chapter, block: place.block,
                                                                              fractionInChapter: 0, offset: place.offset))) }
            return
        }
        let found = shownCut.index(of: (place.block, place.offset))
        let target = spread ? found - found % 2 : found
        if target == index + step {
            // The voice turns the page, not the reader: the controls stay as they are, so a menu or a sheet
            // opened from them never loses the button it came from.
            go(1, hidesControls: false)
        } else if target != index {
            index = target
            printBacks()
            noteScreenEnd()
            if let page = page(index) { model.note(topBlock: page.block, offset: page.offset) }
        }
    }

    /// Shows the page that holds the place after a jump within this chapter: the pages on
    /// screen were cut for this chapter and this window, so the jump only picks another of them, by the same rule
    /// a layout uses. A layout under way reads the place itself when it lands.
    private func showPlace() {
        guard !pages.isEmpty, !laying else { return }
        if busy || curl != nil {
            // A sheet half turned goes: the jump lands on the page it names, not where the turn would have.
            turnGeneration += 1
            curl = nil
            busy = false
        }
        let pastText = model.placeIsPastText
        let target = shownCut.opening(at: model.anchor.place, spread: spread, atEnd: model.openedAtEnd || pastText,
                                      closing: pastText && !model.hasNext)
        if target != index {
            index = target
            printBacks()
        }
        noteScreenEnd()
        layoutNeighboursIfNear()
        if let shown = page(index), case .text = shown.kind { model.noteScreenStart(block: shown.block, offset: shown.offset) }
    }

    /// The character under a point of the view, on whichever page of the spread it falls.
    /// With `onText`, only a point on the typeset run of a line counts: one in the margin beside it gives nil.
    private func spot(at point: CGPoint, in size: CGSize, onText: Bool = false) -> TextSpot? {
        let x = point.x - pageOrigin
        let second = spread && x >= pageSize.width
        let shift = plan.shift(column: second ? 1 : 0)
        let local = CGPoint(x: x - (second ? pageSize.width : 0) - (pageSize.width - textSize.width) / 2 - shift.width,
                            y: point.y - (size.height - area.height) - (pageSize.height - textSize.height) / 2 - shift.height)
        guard curl == nil, let page = page(index + (second ? 1 : 0)) else { return nil }
        if onText {
            guard case .text(let lines) = page.kind,
                  let line = lines.first(where: { local.y >= $0.top && local.y < $0.bottom })
                    ?? lines.last(where: { local.y >= $0.top && local.y < $0.bottom + 6 }),
                  LineSource.covers(local.x, line: line.line, lineX: line.x) else { return nil }
        }
        return Paginator.spot(at: local, on: page)
    }

    /// A tap on a highlight picks it out; with one picked out, a tap anywhere else lets it go. True when the
    /// tap was used up so.
    private func textTapped(at point: CGPoint, in size: CGSize) -> Bool {
        if holding || Date.now.timeIntervalSince(heldAt) < 0.8 {
            holding = false
            return true
        }
        if let spot = spot(at: point, in: size), let mark = model.highlight(at: spot) {
            model.select(mark.id)
            return true
        }
        // A link or a note mark is followed.
        if model.selectedHighlight == nil, let spot = spot(at: point, in: size, onText: true), model.followLink(at: spot) { return true }
        if model.selectedHighlight != nil {
            model.select(nil)
            return true
        }
        return false
    }

    /// A tap while the voice holds the text: on a sentence the voice reads from there, and the page follows it by
    /// itself; elsewhere the tap zone's action, but never a turn.
    private func voiceTapped(at point: CGPoint, in size: CGSize) {
        if holding || Date.now.timeIntervalSince(heldAt) < 0.8 {
            holding = false
            return
        }
        // The controls come up while the voice reads too, even over a sentence (on the Mac a second click puts the
        // row away again); a sentence elsewhere is read from (`VoiceTap`).
        let zone = settings.tapZones.action(at: point, in: size)
        let spot = zone == .controls ? nil : spot(at: point, in: size, onText: true)
        switch VoiceTap(zoneShowsControls: zone == .controls, zoneTurns: zone == .previous || zone == .next, onSentence: spot != nil) {
        case .controls: chrome.toggle()
        case .readFrom: if let spot { model.listen(from: spot) }
        case .zone: perform(zone)
        case .nothing: break
        }
    }

    /// A finger resting on a sentence highlights it.
    private func held(at point: CGPoint, in size: CGSize) {
        holding = false
        heldAt = .now
        guard !busy, !model.listenLocked, let spot = spot(at: point, in: size) else { return }
        if chrome { chrome = false }
        model.highlightSentence(at: spot, colour: settings.highlightColour)
    }

    /// The sheet that is moving.
    private func turning(_ curl: Curl) -> some View {
        // Single page: the current sheet leaves, or the previous one returns. Spread: the right sheet goes left, or the left one right.
        let front = spread ? (curl.direction > 0 ? index + 1 : index) : (curl.direction > 0 ? index : index - 1)
        return CurlSheet(touch: curl.touch, corner: curl.corner, pageSize: pageSize, area: area, spread: spread,
                         mirrored: spread && curl.direction < 0, tight: curl.tight, paper: settings.readerTheme.paper,
                         back: spread ? prints[curl.direction > 0 ? index + 2 : index - 1] : nil,
                         front: face(front))
            .allowsHitTesting(false)
    }

    private func canGo(_ direction: Int) -> Bool {
        direction > 0 ? (index + step < pages.count || model.hasNext) : (index > 0 || model.hasPrevious)
    }

    /// True when the sheet starts on the far side and comes back (single page, going back).
    private func returns(_ direction: Int) -> Bool { !spread && direction < 0 }

    #if !os(tvOS)
    private var drag: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragIntent) { value, intent, _ in
                // The same rules as in the scrolling text: within 30° of horizontal, decided once.
                guard intent == .undecided else { return }
                let decided = GestureArbiter.intent(translation: value.translation, velocity: value.velocity, touches: 1, now: true)
                if decided != .undecided { intent = decided }
            }
            .onChanged { value in
                guard !busy else { return }
                if curl == nil {
                    // The first move of a drag reads the decision before the gesture state holds it: the same rule
                    // on the same move gives the same answer.
                    let intent = dragIntent != .undecided ? dragIntent
                        : GestureArbiter.intent(translation: value.translation, velocity: value.velocity, touches: 1, now: true)
                    guard case .turn(let direction) = intent else { return }
                    guard canGo(direction) else { return }
                    // The pages sit below the strip kept clear at the top; take the sheet where the finger is on it.
                    curl = .begin(direction: direction, grabY: value.startLocation.y - topInset, page: pageSize,
                                  returns: returns(direction))
                    model.readerMoved()
                    if chrome { chrome = false }
                }
                curl?.drag(across: -value.translation.width * CGFloat(curl?.direction ?? 1),
                           down: value.translation.height, page: pageSize)
            }
            .onEnded { value in
                guard !busy, let current = curl else { return }
                settle(current, complete: TurnState.completes(direction: current.direction, travel: value.translation.width,
                                                              predicted: value.predictedEndTranslation.width, width: pageSize.width),
                       acrossSpeed: -value.velocity.width * CGFloat(current.direction))
            }
    }
    #endif

    /// Auto-scroll on pages: the page turns by itself after the time the text would take to scroll past at the
    /// chosen speed, and auto-scroll ends on the last page of the book.
    private func turnByItself() async {
        while model.autoSpeed > 0, !Task.isCancelled {
            // A spread turns two pages at once, so it waits for both.
            let seconds = max(Double(pageSize.height), 200) * Double(step) / (ReaderModel.autoPointsPerSecond * Double(model.autoSpeed))
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, model.autoSpeed > 0 else { return }
            // A turn under the reader's finger or a press to highlight goes first; the page waits for the next round.
            if busy || curl != nil || holding { continue }
            guard canGo(1) else {
                model.autoSpeed = 0
                return
            }
            // Turned by itself: the controls stay as the reader left them.
            go(1, hidesControls: false)
        }
    }

    #if os(tvOS)
    private var remoteTurnHeld: Bool { busy || curl != nil || laying || laidOut == nil || pages.isEmpty }
    #endif

    /// A step from a key or a menu item, by the shared rules.
    private func carryOut(_ step: ReaderStep) {
        switch ReaderMotion.pages(step) {
        case .turn(let direction):
            #if os(tvOS)
            if remote.textBare, remoteTurnHeld {
                remote.pendingTurn.wrappedValue = direction
                return
            }
            #endif
            go(direction)
        case .chapterPage(let last): show(page: last ? pages.count - 1 : 0)
        default: break
        }
    }

    /// Goes straight to a page of this chapter (Home, End).
    private func show(page target: Int) {
        guard !busy, curl == nil, !pages.isEmpty else { return }
        // A spread shows pages from an even one on.
        let target = spread ? target / 2 * 2 : min(max(target, 0), pages.count - 1)
        guard target != index else { return }
        if chrome { chrome = false }
        model.select(nil)
        index = target
        printBacks()
        noteScreenEnd()
        if let page = page(index) { model.note(topBlock: page.block, offset: page.offset) }
    }

    /// A trackpad swipe or a wheel notch, through the same touch sequence and release rule as a finger.
    private func pointerScrolled(_ delta: CGSize, _ phase: PointerScroll.Phase) {
        let result = pointer.handle(delta: delta, phase: phase, time: ProcessInfo.processInfo.systemUptime, width: pageSize.width)
        for output in result.outputs {
            switch output {
            case .beginTurn(let direction):
                guard !busy, curl == nil, canGo(direction) else {
                    pointer.refuse()
                    continue
                }
                curl = .begin(direction: direction, grabY: nil, page: pageSize, returns: returns(direction))
                model.readerMoved()
                if chrome { chrome = false }
            case .dragTurn(let translation):
                guard !busy, let direction = curl?.direction else { continue }
                curl?.drag(across: -translation.width * CGFloat(direction), down: translation.height, page: pageSize)
            case let .endTurn(complete, acrossSpeed):
                guard !busy, let current = curl else { continue }
                settle(current, complete: complete, acrossSpeed: acrossSpeed)
            case .cancelTurn:
                guard !busy, let current = curl else { continue }
                settle(current, complete: false)
            case .tap, .nothing:
                break
            }
        }
        if let flip = result.flip {
            model.readerMoved()
            go(flip)
        }
    }

    #if DEBUG
    /// For filming the turn frame by frame (test runs only): "-uiTestFilmTurns <seconds>" waits that long once the
    /// pages are cut, then pulls sheets by a scripted hand along diagonals, exactly as a finger's drag would move
    /// them (`TurnState.drag`), and lets each go: forward from low on the edge up and over, forward from high on the
    /// edge down and over, and back the same two ways.
    private func filmTurns() async {
        guard UITestMode.isOn, laidOut != nil, let wait = Double(CommandLine.value(after: "-uiTestFilmTurns") ?? "") else { return }
        try? await Task.sleep(for: .seconds(wait))
        let page = pageSize
        // (direction, grab height as a share of the page, total drag as shares of the page: across, down)
        let strokes: [(Int, CGFloat, CGFloat, CGFloat)] = [(1, 0.92, 0.75, -0.45), (1, 0.08, 0.75, 0.45),
                                                            (-1, 0.92, 0.75, -0.45), (-1, 0.08, 0.75, 0.45)]
        for (direction, grab, across, down) in strokes {
            guard !Task.isCancelled else { return }
            while busy || curl != nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard canGo(direction) else { continue }
            curl = .begin(direction: direction, grabY: page.height * grab, page: page, returns: returns(direction))
            model.readerMoved()
            let steps = 60
            for step in 1...steps {
                let share = CGFloat(step) / CGFloat(steps)
                curl?.drag(across: page.width * across * share, down: page.height * down * share, page: page)
                try? await Task.sleep(for: .milliseconds(25))
            }
            if let current = curl { settle(current, complete: true, acrossSpeed: page.width) }
            try? await Task.sleep(for: .seconds(1.2))
        }
    }
    #endif

    private func go(_ direction: Int, hidesControls: Bool = true) {
        guard !busy, curl == nil, canGo(direction) else { return }
        if hidesControls, chrome { chrome = false }
        let start = TurnState.tapped(direction: direction, page: pageSize, returns: returns(direction))
        curl = start
        Task { settle(start, complete: true) }
    }

    /// Carries the sheet to the other side or lets it fall back, then commits the page change.
    private func settle(_ current: Curl, complete: Bool, acrossSpeed: CGFloat = 0) {
        busy = true
        turnGeneration += 1
        let turnID = turnGeneration
        let target = current.rest(complete: complete, page: pageSize)
        let motion = current.release(to: target, acrossSpeed: acrossSpeed, page: pageSize, reduceMotion: reduceMotion)
        withAnimation(motion) {
            curl?.touch = target
        } completion: {
            guard turnID == turnGeneration else { return }
            if complete, settings.turnHaptics { TurnFeedback.landed() }
            var destination = index + current.direction * step
            if complete, destination < 0, index > 0 { destination = 0 }
            if !complete {
                curl = nil
                busy = false
            } else if destination >= 0, destination < pages.count {
                model.select(nil)
                index = destination
                printBacks()
                curl = nil
                busy = false
                noteScreenEnd()
                if let page = page(index) { model.note(topBlock: page.block, offset: page.offset) }
            } else {
                // The view is rebuilt when the new chapter arrives; if at a book boundary, unlock input cleanly.
                // The pages already cut for the chapter it lands in go with it, so the rebuilt view is never blank.
                let crossing = current.direction > 0 ? nextCut : previousCut
                if !crossing.pages.isEmpty {
                    model.crossingPages = (model.chapter + current.direction, crossing, spread, current.direction < 0)
                }
                let token = model.loadToken
                Task {
                    if current.direction > 0 { await model.next() } else { await model.previous() }
                    if model.loadToken == token, turnID == turnGeneration {
                        curl = nil
                        busy = false
                    }
                }
            }
        }
    }

    /// How the text is set right now: the reader's choices, the theme's ink and the book's language.
    private var typography: Typography {
        settings.typography(ink: settings.readerTheme.ink.resolve(in: environment).cgColor, language: model.content?.metadata.language)
    }

    /// Paginates the chapter away from the main thread, so opening a book never stutters.
    private func layout() async {
        guard wantedTextSize.width > 40, wantedTextSize.height > 40 else { return }
        // Nothing is cut before the window's geometry is committed: a cut for a size or a situation the window is
        // about to leave would be cut again at once.
        guard committed else { return }
        let size = wantedTextSize, typography = typography
        // The pages on screen are cut for exactly this already: a layout asked for before the view knew its size
        // runs once it does, and the one asked for that size then finds the pages cut (the opening's one cut).
        if !pages.isEmpty, let laidOut, laidOut.size == size, laidOut.typography == typography, shownSpread == wantsSpread {
            return
        }
        laying = true
        layouts += 1
        let mine = layouts
        defer { if layouts == mine { laying = false } }
        let fonts = model.fonts
        // Neighbours cut for the old size are of no use now.
        neighbours?.cancel()
        neighbours = nil
        neighboursCut = false
        if !pages.isEmpty, laidOut != nil {
            // A control being dragged sends many values; only the one it rests on is laid out.
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
        }
        let blocks = model.blocks, endsBook = !model.hasNext, spread = wantsSpread, chapter = model.chapter
        // The reader on the closing page stays on it.
        var closing = false
        if let shown = page(index), case .end = shown.kind { closing = true }
        // Pages are always cut from the chapter's start, so the first page is the top of the chapter on this screen and
        // turning back never meets a page cut another way. The page shown is the one that holds the reader's place
        // (its spread, in two columns); the place may then stand lower than the first line on another screen.
        // A chapter entered backwards from the next one shows its last page; so does a place past the last character
        // (saved on the closing page), which on the last chapter shows the closing page.
        let atEnd = model.openedAtEnd
        let pastText = model.placeIsPastText
        // The chapter set at this width in this look is kept: a change of the height only cuts its line table again
        // and sets no line. Taken with the blocks: when the text changes meanwhile, this cut keeps to the old one's.
        let columns = model.columns, shelf = model.shelf
        #if DEBUG
        Self.ruleDuringCutForTests(model)
        #endif
        // The pages the shelf cut for the picture of this page, when they were cut for exactly this: the book opens
        // on that one cut.
        let handed = pages.isEmpty
            ? model.openingCut.take(for: OpeningCutKey(load: model.loadToken, chapter: chapter, textSize: size, spread: spread,
                                                       typography: typography, atEnd: atEnd || pastText, endsBook: endsBook))
            : nil
        if pastText, endsBook { closing = true }
        let cut: ChapterPages
        if let handed {
            cut = handed
            #if DEBUG
            if UITestMode.isOn, handed.column?.isGiven == true { model.fromIndexForTests += 1 }
            #endif
        } else {
            // The background index waits while the open book lays out.
            LineIndex.shared.layoutBegan()
            defer { LineIndex.shared.layoutEnded() }
            // A table the page index keeps for this chapter at this width: the pages are cut from it at once and only
            // the lines of the pages shown are shaped.
            let stored = await storedTable(chapter: chapter, blocks: blocks, width: size.width, typography: typography)
            var made = await Self.paginate(blocks: blocks, size: size, typography: typography, fonts: fonts, endsBook: endsBook,
                                           chapter: chapter, spread: spread, atEnd: atEnd || pastText, columns: columns, stored: stored,
                                           shelf: shelf)
            if let column = made.column, column.isGiven {
                // The pages around the place are shaped now, away from the main thread, each line checked against the
                // table; one that fails drops the table and the chapter is set by a search.
                let at = made.opening(at: model.anchor.place, spread: spread, atEnd: atEnd || pastText, closing: closing)
                let around = PageWindow.places(around: at, step: spread ? 2 : 1).clamped(to: made.pages.indices)
                await Self.preshape(Array(made.pages[around]))
                #if DEBUG
                if UITestMode.isOn { model.fromIndexForTests += 1 }
                #endif
                if column.checkFailed {
                    dropTable(chapter: chapter, width: size.width, typography: typography)
                    made = await Self.paginate(blocks: blocks, size: size, typography: typography, fonts: fonts, endsBook: endsBook,
                                               chapter: chapter, spread: spread, atEnd: atEnd || pastText, columns: columns,
                                               shelf: shelf)
                }
            }
            cut = made
        }
        // A cut of the words from before a change of the text is never shown.
        guard !Task.isCancelled, model.chapter == chapter, model.columns === columns else { return }
        // The place as it is now: a turn made while the pages were being cut has moved it.
        let opening = cut.opening(at: model.anchor.place, spread: spread, atEnd: atEnd || pastText, closing: closing)
        let show = {
            if busy || curl != nil {
                turnGeneration += 1
                curl = nil
                busy = false
            }
            // The pages held are of the old cut.
            window.reset(drop: { place in page(place).map(Self.release) })
            pages = cut.pages
            shownCut = cut
            shownSpread = spread
            laidOut = (size, typography)
            model.crossingPages = nil
            index = opening
            model.noteFirstFrame()
        }
        if spread != shownSpread, !pages.isEmpty {
            // A cross-fade, which is no motion, so it stays with Reduce Motion too.
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), show)
        } else {
            show()
        }
        noteScreenEnd()
        showPageLabel()
        // A chapter opened at its end keeps its place past the chapter's text: no layout
        // writes a place. The book learns where the page on screen starts, so a bookmark set now takes the words the reader sees.
        if let shown = page(index), case .text = shown.kind { model.noteScreenStart(block: shown.block, offset: shown.offset) }
        prints = [:]
        previousCut = ChapterPages()
        nextCut = ChapterPages()
        neighboursCut = false
        keepColumns(width: size.width, typography: typography)
        layoutNeighboursIfNear()
        moveWindow()
        printBacks()
        // The chapter's lines go to the page index: stored for a settled window, checked against what is stored.
        tellIndex(chapter: chapter, column: cut.column, blocks: blocks)
    }

    #if DEBUG
    /// For a test run: a replacement rule arrives while the first cut is under way ("-uiTestRuleDuringCut <find>" with
    /// "-uiTestSyncRuleReplace <replace>"), once per launch, as a sync can bring it right after a book opens.
    private static var ruleDuringCutSent = false

    private static func ruleDuringCutForTests(_ model: ReaderModel) {
        guard UITestMode.isOn, !ruleDuringCutSent, let find = CommandLine.value(after: "-uiTestRuleDuringCut"),
              let replace = CommandLine.value(after: "-uiTestSyncRuleReplace") else { return }
        ruleDuringCutSent = true
        model.setReplacements((model.book?.replacements ?? []) + [TextReplacement(find: find, replace: replace, scope: .book)])
    }
    #endif

    /// Hands the chapter on screen to the page index (`LineIndex.shown`): stored and pinned when the window's last
    /// commit is final.
    private func tellIndex(chapter: Int? = nil, column: ChapterLines? = nil, blocks: [Block]? = nil) {
        guard let column = column ?? (pages.isEmpty ? nil : shownCut.column) else { return }
        LineIndex.shared.shown(model, chapter: chapter ?? model.chapter, column: column, blocks: blocks ?? model.blocks,
                               final: geometry?.isFinal ?? true, situation: geometry?.situation(columns: spread ? 2 : 1) ?? "pages")
    }

    /// In a spread each turning sheet is printed on both sides: the right page going forward carries the next
    /// left page on its back, the left page going back carries the previous right page. Their pictures are made
    /// right after the pages change, so a turn starts at once.
    private func printBacks() {
        guard spread else { return }
        let wanted = [index + 2, index - 1].filter { page($0) != nil }
        prints = prints.filter { wanted.contains($0.key) }
        // A picture on a back is decoded first, away from the main thread: the print takes it from the cache.
        let pictures = wanted.compactMap { at -> BookPicture.Ref? in
            if case .image(let picture)? = page(at)?.kind { picture } else { nil }
        }
        let fit = textSize, scale = displayScale
        Task {
            await Task.yield()
            // The pages are in the window: printed once laid out, never shaped here on the main thread.
            for at in wanted { await window.ready(at) }
            if !pictures.isEmpty { await Self.decode(pictures, fit: fit, scale: scale) }
            for at in wanted where prints[at] == nil {
                // The renderer draws outside the window: it is told the window's light or dark look, or a theme that
                // follows it ("Automatic") gives the back of a dark page the day paper.
                let renderer = ImageRenderer(content: face(at).environment(\.colorScheme, environment.colorScheme))
                renderer.scale = environment.displayScale
                if let image = renderer.cgImage { prints[at] = Image(decorative: image, scale: environment.displayScale) }
            }
        }
    }

    /// Cuts pages away from the main actor, in the task that asks for them: when that task is cancelled (a newer
    /// layout replaced it), the cutting stops early and its result is dropped.
    @concurrent
    nonisolated private static func paginate(blocks: [Block], size: CGSize, typography: Typography, fonts: FontBook, endsBook: Bool,
                                             chapter: Int, anchor: (block: Int, offset: Int)? = nil, spread: Bool,
                                             atEnd: Bool = false, columns: ChapterColumns, stored: LineTable? = nil,
                                             shelf: LayoutShelf? = nil) async -> ChapterPages {
        guard !Task.isCancelled else { return ChapterPages() }
        return Paginator.pages(blocks: blocks, size: size, typography: typography, fonts: fonts, endsBook: endsBook, chapter: chapter,
                               anchor: anchor, spread: spread, atEnd: atEnd, columns: columns, stored: stored, shelf: shelf)
    }

    /// The chapter on screen and its neighbours, set at this width in this look, stay in memory whatever the cache's
    /// budget: a change of the page height cuts them again without setting a line.
    private func keepColumns(width: CGFloat, typography: Typography) {
        let around = [model.chapter - 1, model.chapter, model.chapter + 1].filter { model.chapters.indices.contains($0) }
        model.columns.pin(Set(around.map { ChapterColumnKey(chapter: $0, width: width, typography: typography) }))
    }

    @concurrent
    nonisolated private static func decode(_ pictures: [BookPicture.Ref], fit: CGSize, scale: CGFloat) async {
        for picture in pictures { _ = picture.image(frame: BookImage.frame(of: picture, in: fit), scale: scale) }
    }

    /// Cuts the neighbouring chapters only when the reader is within a few pages of an end of this one: a turn across
    /// that end needs them, a page in the middle of the chapter does not. Once per layout, or again when a
    /// neighbouring chapter was just read (`again`).
    private func layoutNeighboursIfNear(again: Bool = false) {
        if again { neighboursCut = false }
        guard !neighboursCut, !pages.isEmpty else { return }
        let near = 3 * step
        guard index < near || index >= pages.count - near else { return }
        neighboursCut = true
        layoutNeighbours()
    }

    /// Paginates the neighbouring chapters in the background, for turns across the end of this one. A newer call
    /// cancels the one before, so pages cut for an old size never pile up behind the ones that matter.
    private func layoutNeighbours() {
        neighbours?.cancel()
        neighbours = nil
        guard textSize.width > 40, textSize.height > 40, textSize == wantedTextSize else { return }
        let size = textSize, typography = typography, fonts = model.fonts, last = model.chapters.count - 1, spread = spread
        let columns = model.columns
        let next = model.hasNext ? model.cachedBlocks(of: model.chapter + 1).map { (model.chapter + 1, $0) } : nil
        let previous = model.hasPrevious ? model.cachedBlocks(of: model.chapter - 1).map { (model.chapter - 1, $0) } : nil
        let shelf = model.shelf
        neighbours = Task(priority: .utility) {
            func cut(_ part: (Int, [Block])?, atEnd: Bool) async -> ChapterPages {
                guard let part else { return ChapterPages() }
                let stored = await storedTable(chapter: part.0, blocks: part.1, width: size.width, typography: typography)
                // The pages a turn across the end shows are laid out by the window, once they are beside the page shown.
                return await Self.paginate(blocks: part.1, size: size, typography: typography, fonts: fonts, endsBook: part.0 == last,
                                           chapter: part.0, spread: spread, columns: columns, stored: stored, shelf: shelf)
            }
            let after = await cut(next, atEnd: false)
            guard !Task.isCancelled else { return }
            let before = await cut(previous, atEnd: true)
            // Pages cut for another size or another look of the text must not lie next to these.
            guard !Task.isCancelled, size == textSize, typography == self.typography else { return }
            // Pages of an older cut of the neighbours leave the window.
            window.discard(where: { !pages.indices.contains($0) }, drop: { place in page(place).map(Self.release) })
            nextCut = after
            previousCut = before
            moveWindow()
            printBacks()
        }
    }
}

nonisolated extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
