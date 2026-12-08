import Formats
import Library
import ReaderCore
import ReaderLayout
import SwiftUI

/// The reading screen of a book of fixed pages: PDF, DjVu and comics. As the text of a reflowing book, the pages
/// turn one screen at a time in one column or two (`PageTurner`), or run down one column that scrolls
/// (`PageColumn`); they zoom with a pinch. A tap in the middle shows the reader's controls, the same as for a book
/// of text (`ReaderView`).
struct PageReaderView: View {
    let model: ReaderModel
    let pager: PageReaderModel
    @Binding var chrome: Bool
    /// Carries out a tap action the pages do not handle themselves.
    let perform: (TapAction) -> Void

    @Environment(AppSettings.self) private var settings
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// The window's situation: its margins, as the text of a reflowing book has them.
    @Environment(\.windowGeometry) private var geometry
    /// Play was pressed on a book without text: a short note says there is nothing to read aloud.
    @State private var noText: Int?
    @State private var request = PageTurnRequest()
    /// Where the bars stand while they are away, in the window's coordinates (`readerHiddenBars`).
    @Environment(\.readerHiddenBars) private var hiddenBars
    /// The top-left corner of the pages in the window, to tell a tap where a hidden bar stands.
    @State private var origin: CGPoint = .zero

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if !pager.ready || pager.viewport.width < 1 {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if pager.count == 0 {
                    ContentUnavailableView("This book has no pages", systemImage: "doc")
                } else if pager.vertical {
                    PageColumn(pager: pager, marks: marks, request: request, tapped: tapped, held: held)
                } else {
                    PageTurner(pager: pager, marks: marks, chrome: $chrome, request: request, tapped: tapped, held: held)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onChange(of: proxy.size, initial: true) { _, size in
                pager.viewport = size
                pager.topInset = Self.topInset
            }
            .onChange(of: proxy.frame(in: .global).origin, initial: true) { _, corner in origin = corner }
            // Two columns in a window wider than tall, one in an upright one (a phone or an iPad held upright, a narrow
            // Mac window), whatever the device; the column that scrolls keeps the side margins of the window's situation.
            .onChange(of: situation, initial: true) { _, new in
                pager.situationColumns = new.columns
                pager.sideMargin = new.margin
            }
        }
        #if os(iOS) || os(visionOS)
        // The pages use the whole screen; the bar at the top floats over them. A page placed at its top starts
        // below the sensor housing (`PageReaderModel.topInset`).
        .ignoresSafeArea(.container, edges: .top)
        #endif
        .background(settings.readerTheme.paper)
        .overlay {
            if noText != nil {
                NoTextNotice(typeset: pager.isTypeset)
                    .padding(.horizontal, 16)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: noText)
        .onChange(of: model.noTextCalls) { _, call in
            noText = call
            AccessibilityNotification.Announcement(NoTextNotice.message(typeset: pager.isTypeset)).post()
        }
        .task(id: noText) {
            guard noText != nil else { return }
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { noText = nil }
        }
        // Typeset pages take the theme's paper and ink as they look now (Automatic follows the appearance).
        .onChange(of: "\(settings.readerTheme.rawValue)|\(colorScheme == .dark)", initial: true) {
            pager.themeTone = settings.readerTheme.pageTone(dark: colorScheme == .dark)
        }
        #if os(iOS) || os(macOS)
        // The system's prompt to download the languages the Translate menu asks for.
        .modifier(PageTranslationDownloadHost(translation: pager.translation))
        // The text of the pages on screen is translated once they have stayed a moment, then the next screen's.
        .task(id: TranslationScreen(pages: pager.ready ? pager.shownPages : [],
                                    on: pager.translation?.canWork ?? false, generation: pager.translation?.generation ?? 0)) {
            await pager.translation?.show(pager.ready ? pager.shownPages : [])
        }
        #endif
        #if DEBUG
        .task { await flipIfAsked() }
        #endif
        .task {
            MemoryPressure.shared.start()
            pager.appSettings = settings
            pager.displayScale = displayScale
            await pager.load()
        }
        .onChange(of: displayScale) { _, scale in pager.displayScale = scale }
        // A jump through the contents, a find or a bookmark moves the reader model; the pages follow it.
        .onChange(of: model.loadToken) { pager.followReader() }
        // A step to a find on the page already shown moves nothing (the whole page is the screen), but a zoomed page
        // moves to it.
        .onChange(of: model.search.current) { pager.revealFind() }
        .onChange(of: model.followToken) { pager.followVoice() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { pager.purge(all: true) } }
        // A memory warning (iOS) or memory pressure (macOS) lets the pictures and the book's decoded layers go.
        .onReceive(NotificationCenter.default.publisher(for: MemoryPressure.purged)) { _ in
            pager.purge(all: false)
            model.releaseRunningLines()
        }
        // Keys and menu items come as steps from the reader, which reads the key map (and turns ← and → round in
        // a book read from right to left). A page step moves a zoomed or tall page first, then turns.
        .readerFocus(model: model) { carryOut($0) }
        // While the voice holds the text (or the lock is closed) only the voice turns the page.
        .accessibilityAction(named: "Next page") { if !model.voiceHoldsText(settings) { ask(1) } }
        .accessibilityAction(named: "Previous page") { if !model.voiceHoldsText(settings) { ask(-1) } }
        // A three-finger swipe turns the page, toward the later pages as the book runs.
        .accessibilityScrollAction { edge in
            guard !model.voiceHoldsText(settings) else { return }
            switch edge {
            case .leading: ask(pager.rightToLeft ? -1 : 1)
            case .trailing: ask(pager.rightToLeft ? 1 : -1)
            case .top: ask(1)
            case .bottom: ask(-1)
            }
        }
    }

    /// The columns and the side margin of this window: two columns in a window wider than tall, by the window's
    /// shape alone, and the side margins of the text in this window's situation.
    private var situation: PageSituation {
        let profile = geometry?.profile(settings) ?? settings.profile
        let size = pager.viewport
        return PageSituation(columns: size.width > size.height ? 2 : 1, margin: CGFloat(profile.margins.left + profile.margins.right) / 2)
    }

    /// The height of the sensor housing at the top of the screen, which the pages are drawn under.
    private static var topInset: CGFloat {
        #if os(iOS) || os(visionOS)
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.safeAreaInsets.top ?? 0
        #else
        0
        #endif
    }

    private func carryOut(_ step: ReaderStep) {
        switch step {
        case .nextPage, .previousPage: keyTurn(step.direction, pans: true, scrolls: true)
        case .lineDown, .lineUp: keyTurn(step.direction, scrolls: true)
        // A book of pages has a page for each of its parts: Home and End go to its first and last page.
        case .chapterStart, .chapterEnd: pager.goFromPanel(to: step == .chapterEnd ? pager.count - 1 : 0)
        }
    }

    /// A turn asked for by a key: the reader already counts it as a move of its own.
    private func keyTurn(_ step: Int, pans: Bool = false, scrolls: Bool = false) {
        request = PageTurnRequest(step: step, number: request.number + 1, pans: pans, scrolls: scrolls)
    }

    private func ask(_ step: Int, pans: Bool = false, scrolls: Bool = false) {
        model.readerMoved()
        request = PageTurnRequest(step: step, number: request.number + 1, pans: pans, scrolls: scrolls)
    }

    /// The marks every page may carry right now.
    private var marks: PageMarks {
        let search = model.search.paint
        return PageMarks(highlights: model.highlights, selected: model.selectedHighlight, finds: search.marks, currentFind: search.current,
                         spoken: settings.spokenMark == .none ? nil : model.narrator.currentMark)
    }

    /// A tap: on a highlight it picks it out; otherwise the zone it falls in says what to do. In a book read
    /// from right to left the left and right columns change places, so the forward zone is on the left.
    private func tapped(at point: CGPoint) -> Int {
        // On visionOS the controls hang outside the window, so a pinch does what its zone says, as a click does on
        // the Mac.
        #if os(iOS)
        if chrome { chrome = false; return 0 }
        #endif
        if model.listenLocked { return 0 }
        #if os(iOS)
        // Where a bar stood before it stepped aside, a tap brings the controls back rather than turning the page:
        // the reader reached for a button there.
        if hiddenBars.holds(point, from: origin) { chrome = true; return 0 }
        #endif
        if model.voiceHoldsText(settings) {
            voiceTapped(at: point)
            return 0
        }
        if let (page, local) = pagePoint(point), let mark = pager.highlight(at: local, on: page) {
            model.select(mark.id)
            return 0
        }
        if model.selectedHighlight != nil {
            model.select(nil)
            return 0
        }
        let size = pager.viewport
        let mirrored = pager.rightToLeft ? CGPoint(x: size.width - point.x, y: point.y) : point
        switch settings.tapZones.action(at: mirrored, in: size) {
        case .previous:
            model.readerMoved()
            return -1
        case .next:
            model.readerMoved()
            return 1
        case .controls:
            chrome.toggle()
            return 0
        case let other:
            perform(other)
            return 0
        }
    }

    /// A tap while the voice holds the text: on a word the voice reads from its sentence, and the pages follow it by
    /// themselves; elsewhere the tap zone's action, but never a turn.
    private func voiceTapped(at point: CGPoint) {
        // The zone of the controls wins over the word under the finger, so they always come back (`VoiceTap`).
        let size = pager.viewport
        let mirrored = pager.rightToLeft ? CGPoint(x: size.width - point.x, y: point.y) : point
        guard settings.tapZones.action(at: mirrored, in: size) != .controls, pager.hasText, let (page, local) = pagePoint(point) else {
            zoneTapped(at: point)
            return
        }
        Task {
            await pager.loadText([page])
            // The reading may have been paused, or the lock closed, while the page's text was read.
            guard model.voiceHoldsText(settings), !model.listenLocked else { return }
            if let offset = pager.wordOffset(at: local, on: page) {
                model.listen(fromChapter: page, block: 0, offset: offset)
            } else {
                zoneTapped(at: point)
            }
        }
    }

    /// The tap zone's action while the voice holds the text: anything but a turn.
    private func zoneTapped(at point: CGPoint) {
        let size = pager.viewport
        let mirrored = pager.rightToLeft ? CGPoint(x: size.width - point.x, y: point.y) : point
        switch settings.tapZones.action(at: mirrored, in: size) {
        case .previous, .next: break
        case .controls: chrome.toggle()
        case let other: perform(other)
        }
    }

    /// A finger resting on text highlights its sentence.
    private func held(at point: CGPoint) {
        guard pager.hasText, !model.listenLocked, let (page, local) = pagePoint(point) else { return }
        if chrome { chrome = false }
        Task {
            await pager.loadText([page])
            pager.highlightSentence(at: local, on: page, colour: settings.highlightColour)
        }
    }

    /// The page under a point of the screen and the point in that page's own points, through the zoom and move
    /// the pages are shown with now.
    private func pagePoint(_ point: CGPoint) -> (Int, CGPoint)? {
        pager.vertical ? pager.columnPoint(point) : pager.screenPoint(point)
    }
}

/// Said when Play is pressed on a book of pages without text: a comic or a scan, or a PDF on a device that cannot
/// read its text.
struct NoTextNotice: View {
    let typeset: Bool

    static func message(typeset: Bool) -> String {
        typeset ? String(localized: "The text of these pages can’t be read aloud on this device.")
            : String(localized: "Pictures only: there is no text to read aloud.")
    }

    var body: some View {
        Label(Self.message(typeset: typeset), systemImage: typeset ? "speaker.slash" : "photo")
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .accessibilityIdentifier("pages.noText")
    }
}
#if DEBUG
extension PageReaderView {
    /// "-uiTestFlip <seconds>,<screens>[,<milliseconds>]": after that pause the reader turns that many screens
    /// forward, one every fifth of a second (or that many milliseconds), rests 20 seconds and turns back the same way,
    /// as a reader flicking through, for the memory of the translation of comics to be watched. The UI tests' own key
    /// presses wait for the app to rest, which the veils' motion never lets it.
    func flipIfAsked() async {
        guard UITestMode.isOn, let asked = CommandLine.value(after: "-uiTestFlip")?.split(separator: ","),
              (2...3).contains(asked.count), let delay = Double(asked[0]), let screens = Int(asked[1]) else { return }
        let interval = asked.count == 3 ? Int(asked[2]) ?? 200 : 200
        try? await Task.sleep(for: .seconds(delay))
        for step in [1, -1] {
            for _ in 0..<screens {
                guard !Task.isCancelled else { return }
                pager.turn(step)
                try? await Task.sleep(for: .milliseconds(interval))
            }
            try? await Task.sleep(for: .seconds(20))
        }
    }
}
#endif

/// The columns and the side margin of the window's situation, for the pages.
private struct PageSituation: Equatable {
    var columns: Int
    var margin: CGFloat
}

#if os(iOS) || os(macOS)
/// What the translation of the pages on screen depends on.
private struct TranslationScreen: Hashable {
    var pages: [Int]
    var on: Bool
    var generation: Int
}
#endif
