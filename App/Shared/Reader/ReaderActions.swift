import ReaderCore
import ReaderLayout
import SwiftUI

/// The names and symbols of the reader's actions (`ReaderAction`, one list for every device), and which work here.
extension ReaderAction {
    var label: String {
        switch self {
        case .contents: String(localized: "Contents")
        case .bookmark: String(localized: "Bookmark this page")
        case .theme: String(localized: "Theme")
        case .listen: String(localized: "Listen from here")
        case .search: String(localized: "Search")
        case .text: String(localized: "Text and layout")
        case .bookmarks: String(localized: "Bookmarks and notes")
        case .autoScroll: String(localized: "Auto-scroll")
        case .twoPages: String(localized: "Two columns")
        case .lockRotation: String(localized: "Lock rotation")
        case .replace: String(localized: "Replace text")
        case .mode: String(localized: "Reading mode")
        case .allPages: String(localized: "All pages")
        case .direction: String(localized: "Reading direction")
        case .cropMargins: String(localized: "Cut margins")
        case .splitPages: String(localized: "Split wide pages")
        case .matchTheme: String(localized: "Match theme")
        case .translate: String(localized: "Translate")
        case .series: String(localized: "Series")
        case .pageLayout: String(localized: "Adapted text")
        }
    }

    /// The short name under the button's symbol while "Button labels" is on (`CaptionedIcon`).
    var caption: String {
        switch self {
        case .contents: String(localized: "Contents")
        case .bookmark: String(localized: "Bookmark")
        case .theme: String(localized: "Theme")
        case .listen: String(localized: "Listen")
        case .search: String(localized: "Search")
        case .text: String(localized: "Text")
        case .bookmarks: String(localized: "Bookmarks")
        case .autoScroll: String(localized: "Auto-scroll")
        case .twoPages: String(localized: "Columns")
        case .lockRotation: String(localized: "Rotation")
        case .replace: String(localized: "Replace")
        case .mode: String(localized: "Reading mode")
        case .allPages: String(localized: "Pages")
        case .direction: String(localized: "Direction")
        case .cropMargins: String(localized: "Margins")
        case .splitPages: String(localized: "Split")
        case .matchTheme: String(localized: "Colour")
        case .translate: String(localized: "Translate")
        case .series: String(localized: "Series")
        case .pageLayout: String(localized: "Adapted")
        }
    }

    var systemImage: String {
        switch self {
        case .contents: "list.bullet"
        case .bookmark: "bookmark"
        case .theme: "circle.lefthalf.filled"
        case .listen: "headphones"
        case .search: "magnifyingglass"
        case .text: "textformat.size"
        case .bookmarks: "bookmark.square"
        case .autoScroll: "arrow.down.to.line.compact"
        case .twoPages: "rectangle.split.2x1"
        case .lockRotation: "lock.rotation"
        case .replace: "arrow.left.arrow.right"
        case .mode: "book"
        case .allPages: "square.grid.3x3"
        case .direction: "arrow.left.and.right"
        case .cropMargins: "crop"
        case .splitPages: "square.split.2x1"
        case .matchTheme: "paintpalette"
        case .translate: "translate"
        case .series: "books.vertical"
        case .pageLayout: "doc.plaintext"
        }
    }

    /// Whether this action works on this device: the one check that leaves an action out of the editor, More and
    /// the row here, rather than showing it dead.
    var isAvailable: Bool {
        switch self {
        case .lockRotation: RotationLock.isSupported
        default: true
        }
    }
}

/// What a tap in one of the nine zones of the page does.
enum TapAction: String, CaseIterable, Identifiable, Codable {
    case previous, next, controls, contents, bookmark, nextTheme, listen, none
    var id: String { rawValue }

    var label: String {
        switch self {
        case .previous: String(localized: "Previous page")
        case .next: String(localized: "Next page")
        case .controls: String(localized: "Show controls")
        case .contents: String(localized: "Contents")
        case .bookmark: String(localized: "Add bookmark")
        case .nextTheme: String(localized: "Next theme")
        case .listen: String(localized: "Listen or pause")
        case .none: String(localized: "Nothing")
        }
    }

    var systemImage: String {
        switch self {
        case .previous: "chevron.backward"
        case .next: "chevron.forward"
        case .controls: "menubar.rectangle"
        case .contents: "list.bullet"
        case .bookmark: "bookmark"
        case .nextTheme: "circle.lefthalf.filled"
        case .listen: "headphones"
        case .none: "nosign"
        }
    }

    static var available: [TapAction] { allCases }
}

/// The page split into three columns and three rows, read left to right, top to bottom.
struct TapZones: Codable, Equatable {
    var actions: [TapAction]

    /// Back on the left and in the top middle, forward on the right and in the bottom middle, controls in the
    /// centre: the most of the page turns, and the hand that holds the phone reaches forward from below.
    static let standard: [TapAction] = [.previous, .previous, .next, .previous, .controls, .next, .previous, .next, .next]

    init(actions: [TapAction] = TapZones.standard) {
        self.actions = Self.normalized(actions)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = (try? container.decode([TapAction].self, forKey: .actions)) ?? Self.standard
        actions = Self.normalized(decoded)
    }

    private static func normalized(_ list: [TapAction]) -> [TapAction] {
        if list.count == standard.count { return list }
        guard !list.isEmpty else { return standard }
        if list.count > standard.count { return Array(list.prefix(standard.count)) }
        return list + standard.dropFirst(list.count)
    }

    /// The zone a point falls in, for a page of `size`: the shared rule, the same for a tap and a click.
    static func zone(of point: CGPoint, in size: CGSize) -> Int {
        TapGrid.zone(of: point, in: size)
    }

    func action(at point: CGPoint, in size: CGSize) -> TapAction {
        let index = Self.zone(of: point, in: size)
        // The controls must always be reachable: with no zone left for them, the centre still shows them.
        if index == TapGrid.centre, !actions.contains(.controls) { return .controls }
        return actions.indices.contains(index) ? actions[index] : .controls
    }
}

/// Keeps the screen in the orientation it is in now, whatever way the phone is turned.
enum RotationLock {
    static var isSupported: Bool {
        #if os(iOS) || os(visionOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    #if os(iOS) || os(visionOS)
    /// Orientations the app allows; read by the app delegate.
    @MainActor static var allowed: UIInterfaceOrientationMask = .allButUpsideDown

    @MainActor static func apply(locked: Bool) {
        guard isSupported,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let mask: UIInterfaceOrientationMask
        if locked {
            switch scene.effectiveGeometry.interfaceOrientation {
            case .landscapeLeft: mask = .landscapeLeft
            case .landscapeRight: mask = .landscapeRight
            default: mask = .portrait
            }
        } else {
            mask = .allButUpsideDown
        }
        guard mask != allowed else { return }
        allowed = mask
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
    #endif
}

/// "Edit toolbar": which actions sit in the toolbar, up to five; the rest stay in More. Opened from a book it lists
/// what applies to that book (`content`), and its five count only those: the pins are one list for every kind of
/// book. From Settings it lists everything.
struct ToolbarEditor: View {
    var content: ReaderCapabilities? = nil
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var full = false

    var body: some View {
        NavigationStack {
            // A grouped form, as every sheet is on iPhone, iPad and the Mac (a Mac list would be one plain column).
            Form {
                Section {
                    ForEach(listed) { action in
                        Button {
                            full = !settings.togglePin(action, for: content)
                        } label: {
                            HStack {
                                Label(action.label, systemImage: action.systemImage).foregroundStyle(.primary)
                                Spacer()
                                if settings.pins.contains(action) {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .contentShape(Rectangle())
                            .animation(.snappy, value: settings.pins.contains(action))
                        }
                        .buttonStyle(.pressable)
                        .accessibilityAddTraits(settings.pins.contains(action) ? .isSelected : [])
                    }
                } header: {
                    Text("In the toolbar, up to \(ReaderAction.maxPins)")
                } footer: {
                    Text(full ? "The toolbar holds \(ReaderAction.maxPins). Uncheck one first."
                              : "Everything you leave unchecked stays in the More menu.")
                }
            }
            .formStyle(.grouped)
            .sheetWidth()
            .sheetTitle("Edit toolbar")
            #if os(iOS) || os(visionOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetBarButton(confirms: true) } }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 380)
        #endif
    }

    private var listed: [ReaderAction] {
        ReaderAction.allCases.filter { $0.isAvailable && $0.pinnable && (content.map($0.applies(to:)) ?? true) }
    }
}

/// The nine zones of the page drawn as a small page; each opens a menu of what a tap there does.
struct TapZonesEditor: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(0..<3, id: \.self) { column in cell(row * 3 + column) }
                    }
                }
            }
            .padding(3)
            .background(.secondary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(maxWidth: 260)
            .frame(maxWidth: .infinity)
            Button("Reset zones") { settings.tapZones = TapZones() }
                .disabled(settings.tapZones == TapZones())
        }
        .padding(.vertical, 4)
    }

    private func cell(_ index: Int) -> some View {
        let action = settings.tapZones.actions[safe: index] ?? TapZones.standard[safe: index] ?? .controls
        return Menu {
            Picker("Tap here", selection: Binding(get: { action }, set: { chosen in
                var zones = TapZones(actions: settings.tapZones.actions)
                if zones.actions.indices.contains(index) {
                    zones.actions[index] = chosen
                    settings.tapZones = zones
                }
            })) {
                ForEach(TapAction.available) { Label($0.label, systemImage: $0.systemImage).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: action.systemImage).font(.body.weight(.semibold))
                Text(action.label).font(.caption2).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
            }
            .foregroundStyle(action == .none ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .frame(maxWidth: .infinity)
            .scaledFrame(height: 64, relativeTo: .caption)
            .background(.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.pressableTile)
        .accessibilityLabel("Zone \(index + 1)")
        .accessibilityValue(action.label)
    }
}

/// Shared keyboard focus and step delivery for all three reading surfaces (`PagedChapter`, `FlowChapter`, `PageReaderView`).
/// While `ReaderSidePanel` is open, focus yields to the panel; closing the panel restores focus to the reading surface.
private struct ReaderFocus: ViewModifier {
    let model: ReaderModel
    let step: (ReaderStep) -> Void
    @Environment(\.readerPanelOpen) private var panelOpen
    @FocusState private var focused: Bool
    #if os(tvOS)
    @Environment(\.remote) private var remote
    #endif

    func body(content: Content) -> some View {
        content
            #if os(tvOS)
            // Apple TV: the text takes the focus only while nothing is over it, so whatever is over it (the bar,
            // a sheet, a card, the choice of where to continue) has the remote's moves and select (a focused view
            // that is only made unfocusable keeps the focus; a disabled one gives it up).
            .focusable(remote.textBare)
            .disabled(!remote.textBare)
            #else
            .focusable()
            #endif
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = !panelOpen }
            .onChange(of: panelOpen) { _, open in focused = !open }
            .onChange(of: model.stepRequest) { _, request in step(request.step) }
            #if os(tvOS)
            // Bare again (the controls put away, a sheet or a card gone): the text has the remote back.
            .onChange(of: remote.textBare) { _, bare in focused = bare && !panelOpen }
            // Only while the text is bare: a move command handled here would never move the focus.
            .onMoveCommand(perform: remote.textBare ? { remote.move($0) } : nil)
            .gesture(TapGesture().onEnded { remote.select() }, isEnabled: remote.textBare)
            .onExitCommand(perform: remote.back)
            #endif
    }
}

extension View {
    func readerFocus(model: ReaderModel, perform step: @escaping (ReaderStep) -> Void) -> some View {
        modifier(ReaderFocus(model: model, step: step))
    }
}
