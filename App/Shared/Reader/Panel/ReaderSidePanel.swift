import ReaderCore
import SwiftUI

/// The side panel of the reader: chapters, bookmarks and pictures (outline, bookmarks and pages for a book of
/// pages). It floats over the text as a glass panel from the edge the reader chose (`AppSettings.panelSide`, the
/// same on every device) and never narrows the page, so the text is not laid out again; the text stays in sight
/// beside it, dimmed. A tap on the text, a swipe towards its edge, Escape or picking an entry closes it.
struct ReaderSidePanel: View {
    @Binding var isOpen: Bool
    let model: ReaderModel
    /// The pages on screen, for a book of fixed pages; nil for a book of text.
    let pager: PageReaderModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(AppSettings.self) private var settings
    /// How far the open panel is dragged, in the panel's own terms: negative towards the edge it came from.
    @State private var drag: CGFloat = 0
    /// The book's pictures, kept while the reader is open so the panel opens on them again at once.
    @State private var catalog = ImageCatalogModel()
    /// Where the panel's tabs are, in `space`: a drag that starts on them moves the tabs, not the panel.
    @State private var tabsFrame: CGRect = .null

    /// The panel's own coordinate space, which stays put while the panel is dragged.
    nonisolated fileprivate static let space = "reader.panel"

    private var side: PanelSide { settings.panelSide }
    private var rightToLeft: Bool { layoutDirection == .rightToLeft }
    /// Where the panel stands, along the layout direction (mirrored for a language read from right to left).
    private var alignment: Alignment { side == .leading ? .leading : .trailing }

    var body: some View {
        GeometryReader { proxy in
            let width = CGFloat(PanelGeometry.width(window: proxy.size.width, height: proxy.size.height))
            let openness = PanelGeometry.openness(translation: drag, width: width)
            // The panel sits inside the safe area; closed, it slides past the inset on its side too (the sensor
            // housing of a phone held sideways), so no strip of glass is left on screen.
            let edge = side.isLeft(rightToLeft: rightToLeft) ? proxy.safeAreaInsets.leading : proxy.safeAreaInsets.trailing
            let away = CGFloat(side.offset(PanelGeometry.closedOffset(width: Double(width), leadingInset: Double(edge))))
            ZStack(alignment: alignment) {
                if isOpen {
                    scrim(width: width)
                        .opacity(openness)
                        .transition(.opacity)
                    PanelContent(model: model, pager: pager, catalog: catalog, short: proxy.size.height < 480,
                                 tabsFrame: $tabsFrame, close: close)
                        .frame(width: width)
                        .frame(maxHeight: .infinity)
                        .padding(PanelGeometry.inset)
                        .offset(x: side.offset(PanelGeometry.offset(forDrag: drag)))
                        #if os(tvOS)
                        // The remote's Back (Menu) button closes it.
                        .onExitCommand(perform: close)
                        #else
                        .simultaneousGesture(swipe(width: width))
                        #endif
                        // Under Reduce Motion it does not slide: its glass lights in and out where it stands
                        // (materializes), as glass does, rather than fading as a flat layer.
                        .transition(reduceMotion ? .identity : .offset(x: away))
                        .accessibilityAddTraits(.isModal)
                        // VoiceOver's escape gesture (two fingers drawing a Z) closes it without going anywhere.
                        .accessibilityAction(.escape) { close() }
                    // Escape closes it, on a Mac and on a keyboard of an iPad.
                    Button("Close contents", action: close)
                        .keyboardShortcut(.cancelAction)
                        .opacity(0).frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .coordinateSpace(.named(Self.space))
        }
        .animation(motion(opening: isOpen), value: isOpen)
        .onChange(of: isOpen) { _, open in if open { drag = 0 } }
        .onChange(of: model.contentToken) { _, _ in catalog = ImageCatalogModel() }
        #if DEBUG
        // "-openPanel [chapters|bookmarks|images]" opens the panel once the book is open, for checking its look.
        .task {
            guard CommandLine.arguments.contains("-openPanel") else { return }
            if let value = CommandLine.value(after: "-openPanel"), let tab = PanelTab(rawValue: value) {
                UserDefaults.standard.set(tab.rawValue, forKey: "reader.panel.tab")
            }
            try? await Task.sleep(for: .seconds(2))
            isOpen = true
        }
        #endif
    }

    /// The text beside the panel, dimmed; a tap or a swipe on it closes the panel. A swipe here is judged against the
    /// panel's own width, as one on the panel is.
    private func scrim(width: CGFloat) -> some View {
        Rectangle().fill(.black.opacity(0.22))
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(perform: close)
            #if !os(tvOS)
            .gesture(swipe(width: width))
            #endif
            .accessibilityElement()
            .accessibilityLabel("Close contents")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }

    private func motion(opening: Bool) -> Animation {
        if reduceMotion { return .easeInOut(duration: 0.2) }
        return opening ? .spring(duration: 0.38, bounce: 0.12) : .smooth(duration: 0.28)
    }

    /// A drag across follows the finger; pushed far enough or flicked towards the edge, the panel closes, else it
    /// springs back. An upright drag is the list's own scrolling and leaves the panel be, and a drag that starts on
    /// the tabs scrubs the tabs.
    #if !os(tvOS)
    private func swipe(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .named(Self.space))
            .onChanged { value in
                guard !tabsFrame.contains(value.startLocation) else { return }
                let across = CGFloat(side.across(value.translation.width, rightToLeft: rightToLeft))
                guard drag != 0 || abs(across) > abs(value.translation.height) * 1.2 else { return }
                drag = across
            }
            .onEnded { value in
                guard drag != 0 else { return }
                let predicted = side.across(value.predictedEndTranslation.width, rightToLeft: rightToLeft)
                if PanelGeometry.closes(translation: drag, predicted: predicted, width: width) {
                    close()
                } else {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.2)) { drag = 0 }
                }
            }
    }
    #endif

    private func close() {
        withAnimation(motion(opening: false)) {
            isOpen = false
        }
    }
}

/// What the panel shows: a header with the book, its tabs and the order toggle, the tab's list, and a footer
/// with the chapter (or page) the reader is in.
private struct PanelContent: View {
    let model: ReaderModel
    let pager: PageReaderModel?
    let catalog: ImageCatalogModel
    /// A window too short for the book's title above the tabs (a phone held sideways).
    let short: Bool
    /// Where the tabs are in the panel's coordinate space, reported up so the panel's swipe leaves them be.
    @Binding var tabsFrame: CGRect
    let close: () -> Void

    @Environment(AppSettings.self) private var settings
    @AppStorage("reader.panel.tab") private var remembered = PanelTab.chapters
    @AppStorage("reader.panel.order.chapters") private var chaptersOrder = PanelOrder.forward
    @AppStorage("reader.panel.order.bookmarks") private var bookmarksOrder = PanelOrder.forward
    @AppStorage("reader.panel.order.images") private var imagesOrder = PanelOrder.forward

    private var tabs: [PanelTab] { PanelTab.shown(pages: pager != nil, hasOutline: !(pager?.outline.isEmpty ?? true)) }
    private var tab: PanelTab { PanelTab.resolved(remembered, among: tabs) }

    private var order: Binding<PanelOrder> {
        switch tab {
        case .chapters: $chaptersOrder
        case .bookmarks: $bookmarksOrder
        case .images: $imagesOrder
        }
    }

    var body: some View {
        let shape = ConcentricRectangle(corners: .concentric(minimum: 22), isUniform: false)
        VStack(spacing: 0) {
            header
            Group {
                switch tab {
                case .chapters:
                    if let pager {
                        PanelOutline(pager: pager, order: order.wrappedValue, picked: close)
                    } else {
                        PanelChapters(model: model, order: order.wrappedValue, picked: close)
                    }
                case .bookmarks:
                    PanelBookmarks(model: model, pager: pager, order: order.wrappedValue, picked: close)
                case .images:
                    if let pager {
                        PanelPages(pager: pager, order: order.wrappedValue, picked: close)
                    } else {
                        PanelImages(model: model, catalog: catalog, order: order.wrappedValue, picked: close)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            footer
        }
        .clipShape(shape)
        // The lists scroll without a standing scroller, as on iPhone and iPad: a Mac with a mouse would draw its
        // legacy scroller over the glass for `.hidden`.
        .scrollIndicators(.never)
        .glassEffect(.regular, in: shape)
        .glassEffectTransition(.materialize)
    }

    /// The book's title with the order toggle, then the tabs; in a short window the title goes and the toggle
    /// stands beside the tabs.
    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let book = model.book, !short {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(book.title)
                        .font(.system(.headline, design: book.titleDesign))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    orderButton
                    closeButton
                }
            }
            HStack(spacing: 8) {
                GlassTabs("Show", selection: Binding(get: { tab }, set: { remembered = $0 }), options: tabs, label: label,
                          symbol: symbol)
                    .tint(settings.accent.tint)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ReaderSidePanel.space)) } action: { tabsFrame = $0 }
                if short || model.book == nil {
                    orderButton
                    closeButton
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
    }

    private var orderButton: some View {
        Button {
            withAnimation(.smooth(duration: 0.3)) { order.wrappedValue = order.wrappedValue.toggled }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(order.wrappedValue == .reversed ? AnyShapeStyle(settings.accent.tint) : AnyShapeStyle(.primary))
                .controlTarget(32)
                .background(order.wrappedValue == .reversed ? settings.accent.color.opacity(0.18) : Color.primary.opacity(0.06),
                            in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.pressableTile)
        .accessibilityLabel(orderLabel)
        .help(orderLabel)
    }

    /// Closes the panel where the reader is: a target for VoiceOver, Switch Control and a pointer alike.
    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .controlTarget(32)
                .background(Color.primary.opacity(0.06), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.pressableTile)
        .accessibilityLabel("Close contents")
        .accessibilityIdentifier("panel.close")
        .help("Close contents")
    }

    private func label(_ tab: PanelTab) -> String {
        switch tab {
        case .chapters: pager == nil ? String(localized: "Chapters") : String(localized: "Contents")
        case .bookmarks: String(localized: "Bookmarks")
        case .images: pager == nil ? String(localized: "Images") : String(localized: "Pages")
        }
    }

    private func symbol(_ tab: PanelTab) -> String {
        switch tab {
        case .chapters: pager == nil ? "list.bullet" : "list.bullet.indent"
        case .bookmarks: "bookmark"
        case .images: pager == nil ? "photo" : "square.grid.2x2"
        }
    }

    private var orderLabel: String {
        switch (tab, order.wrappedValue) {
        case (.bookmarks, .forward): String(localized: "In book order; show the newest first")
        case (.bookmarks, .reversed): String(localized: "Newest first; show in book order")
        case (_, .forward): String(localized: "In book order; show from the end")
        case (_, .reversed): String(localized: "From the end; show in book order")
        }
    }

    /// The chapter (or page) the reader is in, and its number out of all.
    private var footer: some View {
        let (title, count) = place
        return HStack(spacing: 10) {
            Text(title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if let count { Text(count).monospacedDigit().fontWeight(.semibold) }
        }
        .font(.footnote)
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5) }
        .accessibilityElement(children: .combine)
    }

    private var place: (String, String?) {
        if let pager {
            let here = pager.outline.last { $0.page <= pager.page }
            let title = here?.title ?? String(localized: "Page \(pager.name(of: pager.page))")
            return (title, PanelFooter.place(current: pager.page, of: pager.count).map { String(localized: "\($0.number) of \($0.total)") })
        }
        let chapters = model.chapters
        guard chapters.indices.contains(model.chapter) else { return ("", nil) }
        let chapter = chapters[model.chapter]
        let title = chapter.title.isEmpty ? String(localized: "Part \(chapter.index + 1)") : chapter.title
        // The chapter by its position, as the contents number it: "#42 of 151".
        return (title, PanelFooter.place(current: model.chapter, of: chapters.count).map { String(localized: "#\($0.number) of \($0.total)") })
    }
}


/// A row of the panel's lists: the accent fill marks where the reader is.
struct PanelRow<Label: View>: View {
    var current = false
    /// Picked out from the keyboard: the arrow keys move this ring, Return opens the row.
    var keyed = false
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Button(action: action) {
            label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(current ? settings.accent.color : .clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    if keyed {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(current ? settings.accent.onColor.opacity(0.7) : settings.accent.tint, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// A short note in place of an empty list.
struct PanelEmpty: View {
    let title: LocalizedStringKey
    let systemImage: String
    var detail: LocalizedStringKey?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage).font(.title2).foregroundStyle(.secondary)
            Text(title).font(.subheadline.weight(.semibold))
            if let detail { Text(detail).font(.footnote).multilineTextAlignment(.center) }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The panel's lists from a keyboard: the list takes the keys while the panel is open, the arrow keys move a ring
/// through its rows (starting at the reader's own), Return opens the one with the ring.
struct PanelKeys: ViewModifier {
    /// How many rows the list has, top to bottom as shown.
    let count: Int
    /// The row the ring starts on: the reader's own place in the list.
    let start: Int?
    @Binding var selection: Int?
    let open: (Int) -> Void

    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        #if os(tvOS)
        // The Siri Remote sends no arrow keys: the focus engine walks the panel's rows itself, so the list never
        // takes the focus from them.
        content
        #else
        content
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                guard count > 0 else { return .ignored }
                selection = PanelKeyboard.move(selection, start: start, by: press.key == .downArrow ? 1 : -1, count: count)
                return .handled
            }
            .onKeyPress(keys: [.home, .end]) { press in
                guard count > 0 else { return .ignored }
                selection = press.key == .home ? 0 : count - 1
                return .handled
            }
            .onKeyPress(.return) {
                guard let selection, selection < count else { return .ignored }
                open(selection)
                return .handled
            }
        #endif
    }
}

/// "Contents panel: Left / Right", the edge the side panel slides in from, the same choice on every device. It is
/// kept as leading or trailing, so in a language read from right to left the panel stays on the side shown here.
struct PanelSidePicker: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        let rightToLeft = layoutDirection == .rightToLeft
        Picker("Contents panel", selection: Binding(get: { settings.panelSide.isLeft(rightToLeft: rightToLeft) },
                                                    set: { settings.panelSide = PanelSide(left: $0, rightToLeft: rightToLeft) })) {
            Text("Left").tag(true)
            Text("Right").tag(false)
        }
        .accessibilityIdentifier("settings.panelSide")
    }
}
