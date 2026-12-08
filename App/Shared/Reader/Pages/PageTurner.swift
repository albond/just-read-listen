import Formats
import ReaderCore
import ReaderLayout
import SwiftUI

/// Page-by-page reader for fixed-layout pages, with a page-curl turn driven by drag, tap, keys, trackpad or wheel.
/// Supports one or two columns, right-to-left books and zoom.
struct PageTurner: View {
    let pager: PageReaderModel
    let marks: PageMarks
    @Binding var chrome: Bool
    /// A turn asked for by a key or an accessibility action: it turns like a tap.
    let request: PageTurnRequest
    /// A tap at a point of the screen; returns the turn it asks for, 0 for none.
    let tapped: (CGPoint) -> Int
    let held: (CGPoint) -> Void

    init(pager: PageReaderModel, marks: PageMarks, chrome: Binding<Bool>, request: PageTurnRequest, tapped: @escaping (CGPoint) -> Int,
         held: @escaping (CGPoint) -> Void) {
        self.pager = pager
        self.marks = marks
        _chrome = chrome
        self.request = request
        self.tapped = tapped
        self.held = held
        // The screen the model stands on is drawn from the first frame.
        _index = State(initialValue: pager.slot)
        _shownToken = State(initialValue: pager.jumpToken)
    }

    @Environment(AppSettings.self) private var settings
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readerPanelOpen) private var panelOpen
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase

    /// The first face of the screen drawn: the model's screen, except while a jump to the next screen turns to it.
    @State private var index = 0
    @State private var shownToken = 0
    @State private var curl: TurnState?
    /// What the drag in progress is for, decided once when it has moved far enough (`GestureArbiter`).
    @GestureState private var dragIntent: PanIntent = .undecided
    @State private var busy = false
    /// Incremented when a turn settles or a change of the screens cancels one in flight.
    @State private var turnGeneration = 0
    /// Two fingers on a trackpad or a wheel over the pages: a scroll along the book turns the page once.
    @State private var pointer = PointerScroll(scrollFlips: true)
    /// Pictures of faces for the backs of turning sheets in a spread, made ahead of the turn, by face index.
    @State private var prints: [Int: Image] = [:]
    /// Pictures of the faces the next turn either way carries on its sheet, by face index: the page's picture and
    /// where it stands in its column (`sheet`).
    @State private var sheets: [Int: (image: Image, frame: CGRect)] = [:]
    /// Faces of `sheets` and `prints` made before their page's picture was drawn: only these are made again when the
    /// pictures ahead come (`printRough`).
    @State private var rough: Set<Int> = []
    /// What each face of `sheets` and `prints` showed when it was made (`FaceLook`): a print whose face shows something
    /// else now is made again.
    @State private var printedLooks: [Int: FaceLook] = [:]
    /// Zoom of the screen, 1 for fitted, and how far it is moved from the centre.
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panStart: CGSize?
    @State private var pinchStart: (zoom: CGFloat, pan: CGSize)?
    /// The zoom has rested long enough for the part in sight to be drawn sharp.
    @State private var settled = true

    private var viewport: CGSize { pager.viewport }
    private var cell: CGSize { pager.cellSize }
    private var faces: PageFaces { pager.faces }
    private var spread: Bool { faces.columns == 2 }
    private var step: Int { faces.step }
    private var mirror: CGFloat { pager.rightToLeft ? -1 : 1 }
    /// The voice holds the text: only it moves the pages.
    private var holds: Bool { pager.reader.voiceHoldsText(settings) }
    private var zoomed: Bool { zoom > 1.02 }

    /// What the screen drawn depends on: the model's screen, a jump, and how the faces are laid out.
    private struct ScreenKey: Equatable {
        var slot: Int
        var jump: Int
        var faces: PageFaces
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            book
                .scaleEffect(zoom, anchor: .center)
                .offset(pan)
            if let curl { turning(curl).transition(.identity) }
        }
        .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
        // A book read from right to left: the whole book mirrored, the pictures on it turned back (`face`).
        .scaleEffect(x: mirror, y: 1)
        .clipped()
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pages.turner")
        #if !os(tvOS)
        .gesture(drag, isEnabled: !holds)
        .simultaneousGesture(pinch, isEnabled: !holds)
        .simultaneousGesture(SpatialTapGesture().onEnded { tap in
            let turn = tapped(tap.location)
            if turn != 0 { go(turn) }
        })
        #endif
        .onHold { held($0) }
        .onAppear {
            index = pager.slot
            shownToken = pager.jumpToken
            printBacks()
        }
        .onChange(of: ScreenKey(slot: pager.slot, jump: pager.jumpToken, faces: faces)) { old, new in screenChanged(from: old, to: new) }
        // The voice taking the text in the middle of a drag ends it without its release: the sheet goes back.
        .onChange(of: holds) { _, held in
            guard held else { return }
            pinchStart = nil
            panStart = nil
            if !busy, let curl { settle(curl, complete: false) }
        }
        .onChange(of: request) { _, new in
            guard new.step != 0 else { return }
            // Keys move a zoomed screen first, and turn at its edge.
            if new.pans, nudge(CGSize(width: -CGFloat(new.step) * viewport.width * 0.6, height: 0)) { return }
            if new.scrolls, nudge(CGSize(width: 0, height: -CGFloat(new.step) * viewport.height * 0.8)) { return }
            go(new.step)
        }
        .onChange(of: viewport) {
            resetZoom()
            reprint()
        }
        .onChange(of: pager.focusToken) { reveal() }
        // The model knows how the screen is shown, to find a point of it on its page.
        .onChange(of: zoom, initial: true) { _, value in pager.shownZoom = value }
        .onChange(of: pan, initial: true) { _, value in pager.shownPan = value }
        // Prints made before their pictures were drawn are made again once they are; all of them in new colours.
        .onChange(of: pager.aheadToken) { printRough() }
        .onChange(of: "\(settings.readerTheme.rawValue)|\(environment.colorScheme == .dark)|\(pager.matchesTheme)") { reprint() }
        // A face printed before its margins were cut, its marks or its translation came is printed again: only that
        // one, when it changes, never on a frame of the turn.
        .onChange(of: printedFaces.map { look(of: $0) }) { reprintChanged() }
        // The prints are pictures of the screen's size: they go with the app's other pictures.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { dropPrints() } else if phase == .active, sheets.isEmpty, prints.isEmpty { printBacks() }
        }
        .onReceive(NotificationCenter.default.publisher(for: MemoryPressure.purged)) { _ in dropPrints() }
        // Margins are measured when the screen changes, and when cutting them is switched on.
        .task(id: [index, pager.cropping ? 1 : 0]) { await pager.measureCrops(pagesAround(index)) }
        .task(id: index) { await pager.loadText(faces.pages(from: index)) }
        .task(id: [zoom, pan.width, pan.height] as [CGFloat]) {
            settled = false
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled { settled = true }
        }
        #if os(macOS)
        .background {
            ScrollWheelCatcher { delta, phase in
                guard !panelOpen else { return false }
                guard !holds else { return true }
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
            if !panelOpen, !holds { pointerScrolled(delta, phase) }
        })
        #endif
        .background { zoomKeys }
        #if DEBUG
        .task { await filmTurns() }
        #endif
    }

    #if DEBUG
    /// For filming the turn frame by frame (test runs only), as the text does (`PagedChapter.filmTurns`):
    /// "-uiTestFilmTurns <seconds>" waits that long, then pulls sheets by a scripted hand along diagonals, exactly as
    /// a finger's drag would move them, and lets each go: forward low and high, then back the same two ways.
    private func filmTurns() async {
        guard UITestMode.isOn, let wait = Double(CommandLine.value(after: "-uiTestFilmTurns") ?? "") else { return }
        try? await Task.sleep(for: .seconds(wait))
        let strokes: [(Int, CGFloat, CGFloat, CGFloat)] = [(1, 0.92, 0.75, -0.45), (1, 0.08, 0.75, 0.45),
                                                            (-1, 0.92, 0.75, -0.45), (-1, 0.08, 0.75, 0.45)]
        for (direction, grab, across, down) in strokes {
            guard !Task.isCancelled else { return }
            while busy || curl != nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard canGo(direction) else { continue }
            let page = leaf(direction).size
            curl = .begin(direction: direction, grabY: page.height * grab, page: page, returns: returns(direction))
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

    private func pagesAround(_ start: Int) -> [Int] {
        var pages: [Int] = []
        for screen in [start - step, start, start + step] {
            for page in faces.pages(from: screen) where !pages.contains(page) { pages.append(page) }
        }
        return pages
    }

    // MARK: Drawing

    /// The faces lying flat. During a turn they are the ones the moving sheet uncovers.
    private var book: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                if spread {
                    face(curl.map { $0.direction > 0 ? index : index - 2 } ?? index, column: 0)
                    face(curl.map { $0.direction > 0 ? index + 3 : index + 1 } ?? index + 1, column: 1)
                } else {
                    face(curl.map { $0.direction > 0 ? index + 1 : index } ?? index, column: 0)
                }
            }
            // One column and two fade into each other when the screens change shape.
            .id(spread)
            .transition(.opacity)
            // The page a jump landed on lifts once the pages lie still.
            if curl == nil, !busy, !zoomed, let lift = pager.reader.lift, pager.liftReady(lift) { liftPlate(lift) }
        }
        .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
    }

    /// One column of the screen holding face `at` (nothing for a blank or past either end), on the paper.
    private func face(_ at: Int, column: Int, detailed: Bool = true) -> some View {
        let shown = faces.face(at: at).map { face in (face, pager.faceGeometry(face, column: column)) }
        return ZStack(alignment: .topLeading) {
            settings.readerTheme.paper
            if let shown {
                PageTile(pager: pager, item: shown.1.item, shown: shown.1.frame.size,
                         detail: detailed ? detail(of: shown.1.frame, column: column) : nil, zoom: detailed ? zoom : 1,
                         marks: pager.marks(on: shown.0.page, paint: marks))
                    .accessibilityIdentifier("pages.face.\(shown.0.mark)")
                    .scaleEffect(x: mirror, y: 1)
                    .offset(x: shown.1.frame.minX, y: shown.1.frame.minY)
            }
        }
        .frame(width: cell.width, height: cell.height, alignment: .topLeading)
        .clipped()
    }

    /// The part of a face in sight while the screen is zoomed, as a share of it; nil when fitted.
    private func detail(of frame: CGRect, column: Int) -> CGRect? {
        guard zoomed, settled, frame.width > 0, frame.height > 0 else { return nil }
        let centre = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let sight = CGRect(x: centre.x + (-centre.x - pan.width) / zoom, y: centre.y + (-centre.y - pan.height) / zoom,
                           width: viewport.width / zoom, height: viewport.height / zoom)
        let tile = frame.offsetBy(dx: CGFloat(column) * cell.width, dy: 0)
        let seen = sight.intersection(tile)
        guard !seen.isNull, seen.width > 1, seen.height > 1 else { return nil }
        return CGRect(x: (seen.minX - tile.minX) / tile.width, y: (seen.minY - tile.minY) / tile.height,
                      width: seen.width / tile.width, height: seen.height / tile.height)
    }

    /// The sheet that is moving: one column going over, or in a spread the right sheet going left or the left one
    /// right, printed on its back with the face that comes next.
    private func turning(_ curl: TurnState) -> some View {
        let front = spread ? (curl.direction > 0 ? index + 1 : index) : (curl.direction > 0 ? index : index - 1)
        let column = spread ? (curl.direction > 0 ? 1 : 0) : 0
        let leaf = leaf(curl.direction)
        return CurlSheet(touch: curl.touch, corner: curl.corner, pageSize: leaf.size,
                         area: spread ? CGSize(width: 2 * leaf.width, height: leaf.height) : viewport, spread: spread,
                         mirrored: spread && curl.direction < 0, tight: curl.tight, paper: settings.readerTheme.paper,
                         back: spread ? prints[curl.direction > 0 ? index + 2 : index - 1] : nil,
                         front: cut(sheet(front, column: column), column: column, to: leaf))
            .offset(x: spread ? cell.width - leaf.width : 0, y: leaf.minY)
            .allowsHitTesting(false)
    }

    /// The rectangle of the sheet a turn in `direction` carries, in the right column's coordinates (spine at x = 0).
    private func leaf(_ direction: Int) -> CGRect {
        let whole = CGRect(origin: .zero, size: cell)
        guard spread else { return whole }
        let sides = direction > 0 ? [(index + 1, 1), (index + 2, 0)] : [(index, 0), (index - 1, 1)]
        var reach: CGFloat = 0, top = CGFloat.infinity, bottom: CGFloat = 0
        for (at, column) in sides {
            guard let face = faces.face(at: at) else { continue }
            let frame = pager.faceGeometry(face, column: column).frame
            reach = max(reach, column == 1 ? frame.maxX : cell.width - frame.minX)
            top = min(top, frame.minY)
            bottom = max(bottom, frame.maxY)
        }
        top = max(top, 0)
        bottom = min(bottom, cell.height)
        guard reach >= 1, bottom - top >= 1 else { return whole }
        return CGRect(x: 0, y: top, width: min(reach, cell.width), height: bottom - top)
    }

    /// The part of a column's view that lies on a turning sheet (`leaf`), mirrored about the spine for the left column.
    private func cut(_ content: some View, column: Int, to leaf: CGRect) -> some View {
        let x = column == 1 ? leaf.minX : cell.width - leaf.maxX
        return content
            .offset(x: -x, y: -leaf.minY)
            .frame(width: leaf.width, height: leaf.height, alignment: .topLeading)
            .clipped()
    }

    /// A face on a turning sheet: its picture on the paper when made, else the face itself. Drawn live under the
    /// curl's shader, a page's picture went to the GPU again on every step of the sheet: one late frame in ten while
    /// turning, against one in a hundred for the text; a picture made ahead goes once, and the pages turn as
    /// smoothly as the text (measured). Only the page's own part is kept, not the paper around it.
    @ViewBuilder
    private func sheet(_ at: Int, column: Int) -> some View {
        if let print = sheets[at] {
            ZStack(alignment: .topLeading) {
                settings.readerTheme.paper
                print.image
                    .resizable()
                    .frame(width: print.frame.width, height: print.frame.height)
                    .offset(x: print.frame.minX, y: print.frame.minY)
            }
            .frame(width: cell.width, height: cell.height, alignment: .topLeading)
            .clipped()
        } else {
            face(at, column: column, detailed: false)
        }
    }

    /// The top band of the page a jump landed on (or the lines of the find it named), lifted where it stands.
    @ViewBuilder
    private func liftPlate(_ lift: ParagraphLift) -> some View {
        ForEach(0..<step, id: \.self) { column in
            if let face = faces.face(at: index + column), face.page == lift.chapter {
                let geometry = pager.faceGeometry(face, column: column)
                let tile = geometry.frame.offsetBy(dx: CGFloat(column) * cell.width, dy: 0)
                let region = geometry.item.region
                let target = pager.liftTarget(lift).flatMap { rect -> CGRect? in
                    guard region.width > 0, region.height > 0 else { return nil }
                    let sx = tile.width / region.width, sy = tile.height / region.height
                    return CGRect(x: tile.minX + (rect.minX - region.minX) * sx, y: tile.minY + (rect.minY - region.minY) * sy,
                                  width: rect.width * sx, height: rect.height * sy)
                }
                let sight = CGRect(x: 0, y: pager.topInset, width: viewport.width, height: max(viewport.height - pager.topInset, 0))
                if let band = PageLiftBand.band(page: tile, sight: sight, target: target) {
                    ParagraphLiftPlate(lift: lift, band: band, inset: PageLiftBand.corner(pageWidth: tile.width), bounds: band,
                                       paper: settings.readerTheme.paper, tint: settings.accent.tint, model: pager.reader) { plate in
                        self.face(index + column, column: column, detailed: false)
                            .offset(x: CGFloat(column) * cell.width - plate.minX, y: -plate.minY)
                            .frame(width: plate.width, height: plate.height, alignment: .topLeading)
                            .clipped()
                    }
                }
            }
        }
    }

    // MARK: Turning

    private func canGo(_ direction: Int) -> Bool { pager.canTurn(direction) }

    /// True when the sheet starts on the far side and comes back (one column, going back).
    private func returns(_ direction: Int) -> Bool { !spread && direction < 0 }

    /// A horizontal move of the hand in the book's own drawing: mirrored in a book read from right to left.
    private func booked(_ size: CGSize) -> CGSize { CGSize(width: size.width * mirror, height: size.height) }

    #if !os(tvOS)
    private var drag: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragIntent) { value, intent, _ in
                guard intent == .undecided, !zoomed else { return }
                let decided = GestureArbiter.intent(translation: booked(value.translation), velocity: booked(value.velocity), touches: 1, now: true)
                if decided != .undecided { intent = decided }
            }
            .onChanged { value in
                guard !busy else { return }
                if zoomed, curl == nil {
                    // A zoomed screen moves with the finger.
                    if panStart == nil {
                        panStart = pan
                        pager.reader.readerMoved()
                    }
                    let start = panStart ?? pan
                    let moved = booked(value.translation)
                    pan = clamp(CGSize(width: start.width + moved.width, height: start.height + moved.height))
                    return
                }
                let translation = booked(value.translation)
                if curl == nil {
                    let intent = dragIntent != .undecided ? dragIntent
                        : GestureArbiter.intent(translation: translation, velocity: booked(value.velocity), touches: 1, now: true)
                    guard case .turn(let direction) = intent, canGo(direction) else { return }
                    let leaf = leaf(direction)
                    curl = .begin(direction: direction, grabY: value.startLocation.y - leaf.minY, page: leaf.size,
                                  returns: returns(direction))
                    pager.reader.readerMoved()
                    if chrome { chrome = false }
                }
                curl?.drag(across: -translation.width * CGFloat(curl?.direction ?? 1), down: translation.height,
                           page: leaf(curl?.direction ?? 1).size)
            }
            .onEnded { value in
                if let start = panStart {
                    panStart = nil
                    let moved = booked(value.predictedEndTranslation)
                    // A zoomed screen coasts on a little after the finger lifts.
                    withAnimation(spring) { pan = clamp(CGSize(width: start.width + moved.width, height: start.height + moved.height)) }
                    return
                }
                guard !busy, let current = curl else { return }
                let travel = booked(value.translation).width, predicted = booked(value.predictedEndTranslation).width
                settle(current, complete: TurnState.completes(direction: current.direction, travel: travel, predicted: predicted, width: cell.width),
                       acrossSpeed: -booked(value.velocity).width * CGFloat(current.direction))
            }
    }

    private var pinch: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .onChanged { value in
                guard curl == nil, !busy else { return }
                if pinchStart == nil { pinchStart = (zoom, pan) }
                guard let start = pinchStart else { return }
                let next = min(max(start.zoom * value.magnification, 0.8), PageLayout.zoomRange.upperBound)
                let point = booked(CGSize(width: value.startLocation.x - viewport.width / 2, height: value.startLocation.y - viewport.height / 2))
                let moved = PageLayout.pan(keeping: CGPoint(x: point.width, y: point.height), pan: start.pan, from: start.zoom, to: next)
                zoom = next
                pan = next < 1 ? moved : clamp(moved)
            }
            .onEnded { _ in
                pinchStart = nil
                if zoom < 1.02 {
                    withAnimation(spring) { resetZoom() }
                } else {
                    withAnimation(spring) { pan = clamp(pan) }
                }
            }
    }
    #endif

    /// A tap, a key, the voice or a turn by itself: the sheet is taken just above its bottom corner and carried over.
    private func go(_ direction: Int, hidesControls: Bool = true) {
        guard !busy, curl == nil, canGo(direction) else { return }
        if hidesControls, chrome { chrome = false }
        if zoomed { resetZoom() }
        let start = TurnState.tapped(direction: direction, page: leaf(direction).size, returns: returns(direction))
        curl = start
        Task { settle(start, complete: true) }
    }

    /// Carries the sheet to the other side or lets it fall back, then turns the model to the next screen. With
    /// `landing`, the model has moved already (a jump to the next screen) and the drawing catches up.
    private func settle(_ current: TurnState, complete: Bool, acrossSpeed: CGFloat = 0, landing: Int? = nil) {
        busy = true
        turnGeneration += 1
        let turnID = turnGeneration
        let page = leaf(current.direction).size
        let target = current.rest(complete: complete, page: page)
        let motion = current.release(to: target, acrossSpeed: acrossSpeed, page: page, reduceMotion: reduceMotion)
        withAnimation(motion) {
            curl?.touch = target
        } completion: {
            guard turnID == turnGeneration else { return }
            if complete, settings.turnHaptics { TurnFeedback.landed() }
            if complete {
                pager.reader.select(nil)
                if landing == nil { pager.turn(current.direction) }
                index = landing ?? pager.slot
                shownToken = pager.jumpToken
                printBacks()
            }
            curl = nil
            busy = false
        }
    }

    /// The model's screen moved: a jump to the next or previous screen turns to it like a tap, anything else
    /// (a jump further, the screens laid out again) shows at once. A sheet in flight then goes.
    private func screenChanged(from old: ScreenKey, to new: ScreenKey) {
        if new.faces != old.faces {
            cancelTurn()
            resetZoom()
            index = new.slot
            shownToken = new.jump
            prints = [:]
            sheets = [:]
            printBacks()
            return
        }
        guard new.slot != index else {
            shownToken = new.jump
            return
        }
        // Our own turn moves the model in its completion and draws its screen there.
        if busy, curl != nil, new.jump == shownToken { return }
        let direction = pager.jumpDirection
        if new.jump != shownToken, direction != 0, new.slot == index + direction * step, !busy, curl == nil, !reduceMotion {
            shownToken = new.jump
            if zoomed { resetZoom() }
            let start = TurnState.tapped(direction: direction, page: leaf(direction).size, returns: returns(direction))
            curl = start
            let landing = new.slot
            Task { settle(start, complete: true, landing: landing) }
            return
        }
        cancelTurn()
        resetZoom()
        index = new.slot
        shownToken = new.jump
        printBacks()
    }

    private func cancelTurn() {
        guard busy || curl != nil else { return }
        turnGeneration += 1
        curl = nil
        busy = false
    }

    /// A trackpad swipe or a wheel notch, through the same touch sequence and release rule as a finger; on a zoomed
    /// screen it moves the screen.
    private func pointerScrolled(_ delta: CGSize, _ phase: PointerScroll.Phase) {
        if zoomed, curl == nil {
            _ = nudge(booked(delta), animated: false)
            return
        }
        let result = pointer.handle(delta: booked(delta), phase: phase, time: ProcessInfo.processInfo.systemUptime, width: cell.width)
        for output in result.outputs {
            switch output {
            case .beginTurn(let direction):
                guard !busy, curl == nil, canGo(direction) else {
                    pointer.refuse()
                    continue
                }
                curl = .begin(direction: direction, grabY: nil, page: leaf(direction).size, returns: returns(direction))
                pager.reader.readerMoved()
                if chrome { chrome = false }
            case .dragTurn(let translation):
                guard !busy, let direction = curl?.direction else { continue }
                curl?.drag(across: -translation.width * CGFloat(direction), down: translation.height, page: leaf(direction).size)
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
            pager.reader.readerMoved()
            go(flip)
        }
    }

    // MARK: Prints

    /// The faces the next turn either way carries (`sheet`), and in a spread the backs of its sheets: the right face
    /// going forward carries the next left face on its back, the left face going back the previous right one, each
    /// cut to its sheet (`leaf`). Their pictures are made right after the screen changes, from the pictures drawn
    /// so far, and again once the pictures ahead are drawn.
    private func printBacks() {
        let fronts = (spread ? [index, index + 1] : [index - 1, index]).filter { faces.face(at: $0) != nil }
        let backs = spread ? [index + 2, index - 1].filter { faces.face(at: $0) != nil } : []
        sheets = sheets.filter { fronts.contains($0.key) }
        prints = prints.filter { backs.contains($0.key) }
        printedLooks = printedLooks.filter { fronts.contains($0.key) || backs.contains($0.key) }
        let scale = displayScale
        let leaves = [index + 2: leaf(1), index - 1: leaf(-1)]
        Task {
            await Task.yield()
            for at in fronts where sheets[at] == nil {
                let column = spread ? at % 2 : 0
                if let made = printSheet(at, column: column, scale: scale) {
                    sheets[at] = made
                    printedLooks[at] = look(of: at)
                    if !drawn(at, column: column, scale: scale) { rough.insert(at) }
                }
            }
            for at in backs where prints[at] == nil {
                let side = cut(face(at, column: at % 2, detailed: false), column: at % 2, to: leaves[at] ?? leaf(1))
                if let image = render(side, scale: scale) {
                    prints[at] = image
                    printedLooks[at] = look(of: at)
                    if !drawn(at, column: at % 2, scale: scale) { rough.insert(at) }
                }
            }
        }
    }

    /// The faces `printBacks` prints for the screen drawn: the sheets the next turn either way carries, and in a
    /// spread their backs.
    private var printedFaces: [Int] { spread ? [index - 1, index, index + 1, index + 2] : [index - 1, index] }

    /// What a print of a face shows besides the theme: the page's size and the part of it cut, whether its text is
    /// read (its marks are drawn on it then), its highlights, finds and the one picked out, and its translation. The
    /// sentence the voice reads is left out: it moves on every sentence, and a print made for each would cost the turn.
    private struct FaceLook: Equatable {
        var page: Int
        var size: CGSize
        var crop: CGRect
        var text: Bool
        var highlights: [Highlight]
        var selected: UUID?
        var finds: [UUID]
        var currentFind: UUID?
        /// 0 none, 1 coming in, 2 shown.
        var translation: Int
    }

    private func look(of at: Int) -> FaceLook? {
        guard let piece = faces.face(at: at) else { return nil }
        let page = piece.page
        let highlights = marks.highlights.filter { $0.chapter == page }
        let finds = marks.finds.filter { $0.chapter == page }.map(\.id)
        var translation = 0
        #if os(iOS) || os(macOS)
        if let shown = pager.translation?.blocks(on: page) { translation = shown.arriving ? 1 : 2 }
        #endif
        return FaceLook(page: page, size: pager.sizes[safe: page] ?? .zero, crop: pager.crop(of: page), text: pager.texts[page] != nil,
                        highlights: highlights, selected: highlights.contains { $0.id == marks.selected } ? marks.selected : nil,
                        finds: finds, currentFind: marks.currentFind.flatMap { finds.contains($0) ? $0 : nil }, translation: translation)
    }

    /// Prints whose face shows something else now than when they were made are made again; the rest stay.
    private func reprintChanged() {
        var changed = false
        for at in Set(sheets.keys).union(prints.keys) where printedLooks[at] != look(of: at) {
            sheets[at] = nil
            prints[at] = nil
            rough.remove(at)
            changed = true
        }
        if changed { printBacks() }
    }

    /// Lets go of the prints: the app leaves the screen, or memory runs short. The next turn makes them again; until
    /// then a sheet shows its face drawn live.
    private func dropPrints() {
        prints = [:]
        sheets = [:]
        rough = []
        printedLooks = [:]
    }

    /// The page's part of a face, as it is drawn now, and where it stands in its column.
    private func printSheet(_ at: Int, column: Int, scale: CGFloat) -> (image: Image, frame: CGRect)? {
        guard let piece = faces.face(at: at) else { return nil }
        let frame = pager.faceGeometry(piece, column: column).frame
        guard frame.width >= 1, frame.height >= 1 else { return nil }
        let part = face(at, column: column, detailed: false)
            .offset(x: -frame.minX, y: -frame.minY)
            .frame(width: frame.width, height: frame.height, alignment: .topLeading)
            .clipped()
        return render(part, scale: scale).map { ($0, frame) }
    }

    /// A picture of a view at the screen's scale, in this screen's settings and colours.
    private func render(_ content: some View, scale: CGFloat) -> Image? {
        let renderer = ImageRenderer(content: content
            .environment(settings)
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.displayScale, scale))
        renderer.scale = scale
        // The renderer's own picture, with alpha. Under the curl's shader it turns as smoothly as the text; the page
        // as decoded, any picture redrawn from it on the CPU, or an opaque print turned with three times the late
        // frames (measured). Using the renderer holds about 20 MB while a book of pages is open.
        return renderer.cgImage.map { Image(decorative: $0, scale: scale) }
    }

    /// Whether face `at`'s picture is drawn at the size it is shown, so a print of it is final.
    private func drawn(_ at: Int, column: Int, scale: CGFloat) -> Bool {
        guard let piece = faces.face(at: at) else { return true }
        let item = pager.faceGeometry(piece, column: column).item
        return pager.renderer.cached(pager.request(page: item.page, region: item.region, size: item.size, scale: scale)) != nil
    }

    private func reprint() {
        dropPrints()
        printBacks()
    }

    /// The pictures ahead are drawn: only the prints made without their picture are made again. Making every print
    /// again after each turn cost two more pictures of the screen's size on the main thread.
    private func printRough() {
        guard !rough.isEmpty else { return }
        for at in rough {
            sheets[at] = nil
            prints[at] = nil
        }
        rough = []
        printBacks()
    }

    // MARK: Zoom

    private var spring: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)
    }

    private func resetZoom() {
        zoom = 1
        pan = .zero
        pinchStart = nil
        panStart = nil
    }

    /// A move kept inside what the zoomed screen allows.
    private func clamp(_ wanted: CGSize) -> CGSize {
        PageLayout.clampPan(wanted, content: CGSize(width: viewport.width * zoom, height: viewport.height * zoom), viewport: viewport)
    }

    private func setZoom(_ next: CGFloat) {
        let target = min(max(next, PageLayout.zoomRange.lowerBound), PageLayout.zoomRange.upperBound)
        let moved = PageLayout.pan(keeping: .zero, pan: pan, from: zoom, to: target)
        zoom = target
        pan = clamp(moved)
    }

    /// Moves a zoomed screen by a step of the keyboard or wheel; true when it moved, false at its edge or fitted.
    private func nudge(_ delta: CGSize, animated: Bool = true) -> Bool {
        guard zoomed else { return false }
        let kept = clamp(CGSize(width: pan.width + delta.width, height: pan.height + delta.height))
        guard abs(kept.width - pan.width) + abs(kept.height - pan.height) > 0.5 else { return false }
        withAnimation(animated && !reduceMotion ? .easeOut(duration: 0.18) : nil) { pan = kept }
        return true
    }

    /// Brings the part of a page the model asks for (a find, the sentence being read) into sight on a zoomed screen.
    private func reveal() {
        guard let focus = pager.takeFocus(), zoomed else { return }
        for column in 0..<step {
            guard let face = faces.face(at: index + column), face.page == focus.page else { continue }
            let geometry = pager.faceGeometry(face, column: column)
            let region = geometry.item.region
            guard region.width > 0, region.height > 0 else { continue }
            let tile = geometry.frame.offsetBy(dx: CGFloat(column) * cell.width, dy: 0)
            let sx = tile.width / region.width, sy = tile.height / region.height
            let rect = CGRect(x: tile.minX + (focus.rect.minX - region.minX) * sx, y: tile.minY + (focus.rect.minY - region.minY) * sy,
                              width: focus.rect.width * sx, height: focus.rect.height * sy)
            let moved = PageLayout.pan(revealing: rect.insetBy(dx: -8, dy: -24), content: viewport, zoom: zoom, pan: pan, viewport: viewport)
            if moved != pan { withAnimation(spring) { pan = moved } }
            return
        }
    }

    /// ⌘+ and ⌘− zoom, ⌘0 fits the screen again.
    private var zoomKeys: some View {
        Group {
            Button("Zoom In") { withAnimation(spring) { setZoom(zoom * 1.5) } }.keyboardShortcut("=", modifiers: .command)
            Button("Zoom Out") { withAnimation(spring) { zoom / 1.5 < 1.02 ? resetZoom() : setZoom(zoom / 1.5) } }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { withAnimation(spring) { resetZoom() } }.keyboardShortcut("0", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

/// A turn asked for from outside the pages. Each request has its own number, so the same turn twice is seen twice.
struct PageTurnRequest: Equatable {
    var step = 0
    var number = 0
    /// Moves a zoomed screen sideways before turning (the arrow keys).
    var pans = false
    /// Moves a zoomed screen down or up before turning (the space bar, up and down).
    var scrolls = false
}
