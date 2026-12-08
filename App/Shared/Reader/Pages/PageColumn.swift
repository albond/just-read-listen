import Formats
import ReaderCore
import ReaderLayout
import SwiftUI

/// The pages one under another in a column that scrolls without end, as webtoons are read. Only the pages near
/// the screen are drawn. A pinch or a double tap widens the column, which then scrolls sideways too.
struct PageColumn: View {
    let pager: PageReaderModel
    let marks: PageMarks
    let request: PageTurnRequest
    let tapped: (CGPoint) -> Int
    let held: (CGPoint) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppSettings.self) private var settings
    @State private var position = ScrollPosition(edge: .top)
    /// How much wider than fitted the column is.
    @State private var zoom: CGFloat = 1
    /// The pinch as it goes, shown before the column is laid out again at the new width.
    @State private var pinch: CGFloat = 1
    /// Distance from the top of the column to the top of the screen.
    @State private var top: CGFloat = 0
    /// The part of the column on the screen, the room under the bars included; nil before the column first scrolls.
    @State private var visible: CGRect?
    /// The room left at the top for the sensor housing: the column starts below it, and a page placed at its
    /// start stands below it.
    private var inset: CGFloat { pager.topInset }
    /// The scroll is being set by the reader model (a jump), not by the reader's hand. True from the start: the
    /// column reports its top before it is first placed, and that top is not the reader's place.
    @State private var placing = true
    /// The end of the book was in sight at the last scroll.
    @State private var atEnd = false
    /// Where the column was scrolled to bring a part of a page into sight (a find) after the last jump: it stands
    /// at the reader's place there too, though the place kept is still the one the jump named.
    @State private var revealedTop: CGFloat?
    /// The column rests: the book's scroll bar fades a little after it stops.
    @State private var idle = true

    private var viewport: CGSize { pager.viewport }
    /// The voice holds the text: only it moves the column (no scroll, pinch or double-tap zoom).
    private var holds: Bool { pager.reader.voiceHoldsText(settings) }

    var body: some View {
        let strip = pager.strip(zoom: zoom)
        ScrollView(zoom > 1.01 ? [.vertical, .horizontal] : .vertical) {
            // Every page stands where the strip puts it, so a distance down the column is the same place in the book
            // for the scroll, the reader's place and a point under a finger. A lazy stack would put the pages it has not
            // drawn yet at a guessed height, and correct the scroll when it draws them.
            ZStack(alignment: .top) {
                Color.clear.frame(height: inset + strip.height)
                ForEach(near(in: strip), id: \.self) { page in
                    row(page, height: strip.height(of: page))
                        .offset(y: inset + strip.starts[page])
                }
            }
            .frame(minWidth: viewport.width)
        }
        .scrollPosition($position)
        .scrollDisabled(holds)
        // The book's own bar, as a book of text has it (`BookScrollBar`): the place in the whole book. Never, not
        // hidden: a Mac's bar for a mouse would take room beside the pages and come and go with `scrollDisabled`.
        .scrollIndicators(.never)
        .onScrollPhaseChange { _, new in idle = new == .idle }
        .accessibilityIdentifier("pages.scroll")
        .scaleEffect(pinch, anchor: .center)
        .overlay(alignment: .trailing) { BookScrollBar(model: pager, moving: !idle, ink: settings.readerTheme.ink) }
        .onScrollGeometryChange(for: CGPoint.self) {
            CGPoint(x: $0.contentOffset.x + $0.contentInsets.leading, y: $0.contentOffset.y + $0.contentInsets.top)
        } action: { _, offset in
            // The top of the screen in the column, below the room kept at its top, is the place read.
            let y = offset.y
            top = y
            pager.columnTop = y
            pager.columnLeft = offset.x
            guard !placing else { return }
            let place = strip.place(at: y)
            let bottom = strip.place(at: y + viewport.height - inset)
            let end = y + viewport.height - inset >= strip.height - 2
            if place.page != pager.page || abs(place.within - pager.within) > 0.01 || end != atEnd {
                atEnd = end
                pager.scrolled(to: place.page, within: place.within, end: bottom, atEnd: end)
            }
        }
        .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in visible = rect }
        .onChange(of: zoom, initial: true) { _, value in pager.columnZoom = value }
        .contentShape(Rectangle())
        // Apple TV has no touches on the screen: the remote steps through the column (`readerFocus`).
        #if !os(tvOS)
        .gesture(SpatialTapGesture(count: 2).onEnded { _ in if !holds { setZoom(zoom > 1.01 ? 1 : 2) } }
            .exclusively(before: SpatialTapGesture().onEnded { tap in
                let step = tapped(tap.location)
                if step != 0 { scroll(by: CGFloat(step) * viewport.height * 0.85) }
            }))
        .simultaneousGesture(MagnifyGesture(minimumScaleDelta: 0.02)
            .onChanged { value in pinch = min(max(value.magnification, 1 / zoom), 4 / zoom) }
            .onEnded { _ in
                let next = min(max(zoom * pinch, 1), 4)
                pinch = 1
                setZoom(next, animated: false)
            }, isEnabled: !holds)
        #endif
        .onHold { held($0) }
        .onAppear { place() }
        .onChange(of: pager.jumpToken) { place() }
        .onChange(of: pager.sizesVersion) { keepPlace() }
        .onChange(of: pager.focusToken) { reveal() }
        .background { zoomKeys }
        .onChange(of: viewport) { place() }
        .onChange(of: request) { _, new in if new.step != 0 { scroll(by: CGFloat(new.step) * viewport.height * 0.85) } }
        .task(id: [pager.page, pager.cropping ? 1 : 0]) {
            await pager.measureCrops(Array(pager.page - 1...pager.page + 3))
            await pager.loadText(Array(pager.page...pager.page + 1))
        }
    }

    /// The pages on the screen, under the bars too: only they are drawn.
    private func near(in strip: PageStrip) -> Range<Int> {
        guard strip.count > 0 else { return 0..<0 }
        let sight = visible ?? CGRect(x: 0, y: top, width: viewport.width, height: viewport.height)
        let first = strip.place(at: sight.minY - inset).page
        let last = strip.place(at: sight.maxY - inset).page
        return first..<(max(first, last) + 1)
    }

    private func row(_ page: Int, height: CGFloat) -> some View {
        let width = pager.columnWidth(for: page) * zoom
        // The column is drawn at its zoomed width, so a widened column stays sharp.
        let item = ScreenGeometry.Item(page: page, region: PageLayout.rect(pager.crop(of: page), of: pager.sizes[safe: page] ?? .zero),
                                       size: CGSize(width: width, height: height))
        let shown = CGSize(width: width, height: height)
        let tile = PageTile(pager: pager, item: item, shown: shown, marks: pager.marks(on: page, paint: marks))
        return tile
            .overlay(alignment: .topLeading) {
                // The page a jump landed on lifts once the column stands at the place.
                if let lift = pager.reader.lift, lift.chapter == page, lift.started || landed, pager.liftReady(lift) {
                    liftPlate(lift, shown: shown, tile: tile)
                }
            }
            .frame(maxWidth: .infinity)
            .id(page)
    }

    /// The column stands at the reader's place: the jump to it has been carried out and the scroll has arrived
    /// there (as near as it goes at the end of the book). A lift starts only then; once started it plays out.
    private var landed: Bool {
        guard !placing, pager.reader.chapter == pager.page,
              abs((pager.reader.withinPage ?? 0) - pager.within) < 0.0005 else { return false }
        let strip = pager.strip(zoom: zoom)
        let wanted = min(strip.offset(page: pager.page, within: pager.within), max(strip.height + inset - viewport.height, 0))
        return PageLiftBand.columnLanded(top: top, place: wanted, pageHeight: strip.height(of: pager.page), revealed: revealedTop)
    }

    /// The top band of the part of the page in sight (or the lines of the find the jump named), lifted where it
    /// stands, drawn again on the plate from the same tile.
    @ViewBuilder
    private func liftPlate(_ lift: ParagraphLift, shown: CGSize, tile: PageTile) -> some View {
        let page = CGRect(origin: .zero, size: shown)
        let target = pager.liftTarget(lift).flatMap { pager.tileRect(of: $0, on: lift.chapter, shown: shown) }
        if let sight = pager.columnSight(of: lift.chapter), let band = PageLiftBand.band(page: page, sight: sight, target: target) {
            ParagraphLiftPlate(lift: lift, band: band, inset: PageLiftBand.corner(pageWidth: shown.width), bounds: band,
                               paper: settings.readerTheme.paper, tint: settings.accent.tint, model: pager.reader) { plate in
                tile
                    .offset(x: -plate.minX, y: -plate.minY)
                    .frame(width: plate.width, height: plate.height, alignment: .topLeading)
                    .clipped()
            }
        }
    }

    /// Scrolls to the place the reader model keeps.
    private func place() {
        placing = true
        revealedTop = nil
        let page = pager.page, within = pager.within
        position.scrollTo(y: pager.strip(zoom: zoom).offset(page: page, within: within))
        Task {
            // A scroll asked for before the column's first layout is dropped: it is asked again until the column
            // stands there (or can go no further), and only then does the scroll tell the place again.
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(50))
                let strip = pager.strip(zoom: zoom)
                let target = min(strip.offset(page: page, within: within), max(strip.height + inset - viewport.height, 0))
                if abs(top - target) < 1 { break }
                position.scrollTo(y: target)
            }
            placing = false
        }
    }

    /// The sizes of the pages not read at first came in, and pages above the screen may have changed height: the column
    /// stays at the place it showed. A jump under way needs nothing: it aims at its place in the new sizes.
    private func keepPlace() {
        guard !placing, let held = pager.columnPlaceBeforeSizes else { return }
        let strip = pager.strip(zoom: zoom)
        let target = min(strip.offset(page: held.page, within: held.within), max(strip.height + inset - viewport.height, 0))
        guard abs(top - target) >= 1 else { return }
        position.scrollTo(y: target)
    }

    /// Scrolls a part of a page the reader model asks for (a find, the sentence being read) into sight, when it is
    /// out of it: a third of the way down the screen.
    private func reveal() {
        guard let focus = pager.takeFocus() else { return }
        let strip = pager.strip(zoom: zoom)
        let height = strip.height(of: focus.page)
        let start = strip.offset(page: focus.page, within: pager.share(of: focus.rect, on: focus.page))
        let size = pager.sizes[safe: focus.page]?.height ?? 0
        let end = start + (size > 0 ? focus.rect.height / size * height : 0)
        let shown = top..<(top + viewport.height - inset)
        guard !shown.contains(start) || !shown.contains(end) else { return }
        let target = min(max(start - (viewport.height - inset) / 3, 0), max(strip.height + inset - viewport.height, 0))
        placing = true
        revealedTop = target
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { position.scrollTo(y: target) }
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            placing = false
        }
    }

    /// ⌘+ and ⌘− widen and narrow the column, ⌘0 fits it again.
    private var zoomKeys: some View {
        Group {
            Button("Zoom In") { setZoom(min(zoom * 1.5, 4)) }.keyboardShortcut("=", modifiers: .command)
            Button("Zoom Out") { setZoom(max(zoom / 1.5, 1)) }.keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { setZoom(1) }.keyboardShortcut("0", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func scroll(by distance: CGFloat) {
        let strip = pager.strip(zoom: zoom)
        let target = min(max(top + distance, 0), max(strip.height + inset - viewport.height, 0))
        pager.reader.readerMoved()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { position.scrollTo(y: target) }
    }

    /// Widens or narrows the column, keeping the same place at the top of the screen.
    private func setZoom(_ next: CGFloat, animated: Bool = true) {
        let place = pager.strip(zoom: zoom).place(at: top)
        withAnimation(animated && !reduceMotion ? .spring(response: 0.32, dampingFraction: 0.88) : nil) {
            zoom = next
        }
        let strip = pager.strip(zoom: next)
        placing = true
        position.scrollTo(y: strip.offset(page: place.page, within: place.within))
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            placing = false
        }
    }
}
