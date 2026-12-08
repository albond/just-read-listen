import ReaderCore
import SwiftUI

// The reader's panels: each a glass popover hanging from its button, in the look of "Text and layout" on the Mac
// (`TextSheet`), the standard for every reader control panel. Theme, mode and More are these panels on every device;
// on a phone they stay popovers too (`readerPopover`), so the look is the same everywhere.

/// A panel of a few choices: its title above quiet rounded cards, in a popover as tall as its content until it has
/// to scroll. The height comes from the content itself, at once: a popover keeps the size it opened with, so a
/// height measured after it opened left Theme cut short with a scroller and Reading mode with an empty band.
struct PanelPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            page
            ScrollView { page }
                // No standing scroller on the glass (a Mac with a mouse draws one for `.automatic`).
                .scrollIndicators(.never)
        }
        // A popover takes the ideal size; the numbers are only clamps on it.
        .frame(minWidth: 240, idealWidth: PanelSize.idealWidth, maxWidth: .infinity, maxHeight: PanelSize.tallest)
        // A popover on a phone too, never a sheet: the same panel as on the Mac and iPad.
        .presentationCompactAdaptation(.popover)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 18) {
            PanelTitle(Text(title))
            content
        }
        .toggleStyle(.switch)
        .padding(PanelSize.margin)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The title of a reader panel, one look on every device and from every button: bold, in the text's own colour.
struct PanelTitle: View {
    let text: Text

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        text.font(.title3.bold())
            .foregroundStyle(Color.primary)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// The content of a reader panel starts from the system's own look, whatever button it hangs from. A popover
    /// takes the environment of its button: from the glass row it took the row's large type, circular buttons and
    /// icon-only labels, from the window's toolbar the accent as the colour of every text, so one panel looked
    /// different from the row and from the toolbar.
    func panelSurface() -> some View {
        font(.body)
            .foregroundStyle(.primary)
            .buttonStyle(.automatic)
            .labelStyle(.automatic)
            .menuStyle(.automatic)
            .menuIndicator(.automatic)
            .controlSize(.regular)
            .environment(\.inGlassControls, false)
            .environment(\.controlSwitchedOn, false)
    }
}

/// Sizes the scrolling content of a panel: as tall as the content, up to `cap`, and scrolling beyond. In a popover
/// (`fills` false) that holds whatever height it is offered, so the popover follows the content as it grows and
/// shrinks (finds coming in, a section opening); in a sheet (`fills`) the content takes the height it is given.
/// The height comes from the content itself, at once: a measurement taken after the popover opened came too late.
nonisolated struct PanelFit: Layout {
    var cap: CGFloat
    var fills = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let fitted = min(size.height, cap)
        return CGSize(width: proposal.width ?? size.width, height: fills ? (proposal.height ?? fitted) : fitted)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

#if os(iOS) || os(visionOS) || os(tvOS)
extension View {
    /// The bar of a reader panel shown as a sheet: its title in the middle and Close at the leading edge, the same
    /// for every panel (Listen, Search, Text and layout).
    func panelSheetBar(_ title: LocalizedStringKey, close: @escaping () -> Void) -> some View {
        sheetTitle(title)
            #if !os(tvOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", action: close) } }
    }
}
#endif

/// Rows on a quiet rounded background, the full width of the panel, as the cards of "Text and layout".
struct PanelCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A row of a panel: its symbol in the accent in a column of its own (so every row's name starts at one place) and
/// its name, across the whole row, with what the row carries at its trailing edge (a tick, a switch, a value).
struct PanelItemRow<Title: View, Icon: View, Trailing: View>: View {
    let title: Title
    let icon: Icon
    @ViewBuilder var trailing: Trailing
    /// The width of the symbols' column: it follows the text size.
    @ScaledMetric(relativeTo: .body) private var iconColumn: CGFloat = 26

    init(title: Title, icon: Icon, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.icon = icon
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            icon.foregroundStyle(.tint)
                .frame(width: iconColumn)
                .accessibilityHidden(true)
            title.foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing
        }
        .frame(maxWidth: .infinity, minHeight: PanelSize.row, alignment: .leading)
    }
}

/// One choice or action of a panel: its symbol and name across the whole row, ticked when it is the one in use.
struct PanelChoice<Icon: View>: View {
    let title: Text
    let icon: Icon
    var chosen = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PanelItemRow(title: title, icon: icon) {
                if chosen {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            // The whole row takes the click, a touch included.
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A setting that is on or off in a panel: its symbol and name, the switch at the trailing edge of the row, so the
/// switches of a panel line up.
struct PanelToggle: View {
    let title: Text
    let systemImage: String
    @Binding var isOn: Bool

    init<S: StringProtocol>(title: S, systemImage: String, isOn: Binding<Bool>) {
        self.title = Text(title)
        self.systemImage = systemImage
        _isOn = isOn
    }

    var body: some View {
        PanelItemRow(title: title, icon: Image(systemName: systemImage)) {
            Toggle(isOn: $isOn) { title }
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

extension PanelChoice where Icon == Image {
    init(_ title: LocalizedStringKey, systemImage: String, chosen: Bool = false, action: @escaping () -> Void) {
        self.init(title: Text(title), icon: Image(systemName: systemImage), chosen: chosen, action: action)
    }

    init<S: StringProtocol>(_ title: S, systemImage: String, chosen: Bool = false, action: @escaping () -> Void) {
        self.init(title: Text(title), icon: Image(systemName: systemImage), chosen: chosen, action: action)
    }
}

/// A label laid out as a row of a panel (`PanelItemRow`): for a menu among the rows, so its symbol and name line up
/// with theirs.
struct PanelLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        PanelItemRow(title: configuration.title, icon: configuration.icon) {
            Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// The clamps on a panel's size.
enum PanelSize {
    /// No panel grows taller than this; it scrolls instead.
    static let tallest: CGFloat = 640
    /// The least height of a row, a touch target on a touch Mac.
    static let row: CGFloat = 44
    /// The width a panel asks for. Apple TV's type is read from across the room and is far larger than a phone's for
    /// the same style: its panels are wider by as much, or a row's name wraps letter by letter or is squeezed out.
    /// The room around a panel's page: on Apple TV larger by as much as its type, or the page runs up to the sheet's
    /// rounded edges.
    static var margin: CGFloat {
        #if os(tvOS)
        16 * UIFont.preferredFont(forTextStyle: .body).pointSize / 17
        #else
        16
        #endif
    }
    static var idealWidth: CGFloat {
        #if os(tvOS)
        300 * UIFont.preferredFont(forTextStyle: .body).pointSize / 17
        #else
        300
        #endif
    }
}

extension EnvironmentValues {
    /// The tallest a growing panel (Search, Text and layout) may be where it hangs: `PanelSize.tallest`, or less on
    /// the Mac, where a panel from the row along the bottom has to fit above the row in the window. A taller one is
    /// moved by the system under its button, out of the window, as it grows.
    @Entry var panelTallest: CGFloat = PanelSize.tallest
}

/// The reader's themes, each with a swatch of its paper and ink. A choice changes the page at once and closes the
/// panel, as a menu would.
struct ThemePanel: View {
    let selection: ReaderTheme
    let choose: (ReaderTheme) -> Void

    var body: some View {
        PanelPage("Theme") {
            PanelCard {
                ForEach(Array(ReaderTheme.allCases.enumerated()), id: \.element) { index, theme in
                    if index > 0 { Divider() }
                    PanelChoice(title: Text(theme.label), icon: swatch(theme), chosen: theme == selection) { choose(theme) }
                }
            }
        }
    }

    private func swatch(_ theme: ReaderTheme) -> some View {
        // One line in the symbols' column: on Apple TV the type is far larger than the column, and "Aa" broke into
        // "A" above the circle and "a" below it.
        Text(verbatim: "Aa")
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .foregroundStyle(theme.ink)
            .padding(4)
            .background(theme.paper, in: Circle())
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.2)) }
            .accessibilityHidden(true)
    }
}

/// Pages or scroll, each with its symbol. With two columns on screen the choice waits: they turn pages in every
/// mode.
struct ModeChoice: View {
    let selection: ReaderMode
    let twoColumns: Bool
    /// The book is read in translation, which scrolls: the choice waits until the translation is off.
    var translating = false
    let choose: (ReaderMode) -> Void

    var body: some View {
        ForEach(Array(ReaderMode.allCases.enumerated()), id: \.element) { index, mode in
            if index > 0 { Divider() }
            PanelChoice(mode.menuTitle, systemImage: mode.systemImage, chosen: mode == selection) { choose(mode) }
                .disabled(twoColumns || translating)
        }
        if translating {
            Text("A translation is read by scrolling. To turn pages, turn the translation off.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if twoColumns {
            Text("Two columns are read by turning pages. To scroll, choose one column.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Asked once, over the first book opened by a reader who never chose a mode (`AppSettings.asksReadingMode`): pages
/// or scroll, pages picked to start with. A small card of glass in the middle of the page, the same on every device;
/// it waits for "Done", and the reading-mode button changes the answer later.
struct ModeQuestion: View {
    let done: (ReaderMode) -> Void
    @State private var choice = ReaderMode(stored: StoredReadingMode.preselected.rawValue) ?? .pages
    #if os(tvOS)
    /// Apple TV: the question has the remote while it is shown, its focus starting on Done (`ReaderView.textBare`).
    @FocusState private var doneFocused: Bool
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How would you like to read?").font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            PanelCard {
                ModeChoice(selection: choice, twoColumns: false) { choice = $0 }
            }
            Button("Done") { done(choice) }
                .buttonStyle(.glassProminent)
                #if os(tvOS)
                .focused($doneFocused)
                #endif
                .frame(maxWidth: .infinity)
        }
        .padding(16)
        // As wide as a panel, never wider than the window leaves room for.
        .frame(maxWidth: 360)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.modeQuestion")
        #if os(tvOS)
        // Back is Done with the choice shown (pages, picked to start with): the book is read on with it.
        .takesRemote($doneFocused) { done(choice) }
        #endif
    }
}

#if os(macOS)
/// The title of a panel's page as "Text and layout" shows its own, with the way back on a page opened from
/// another one and a search field under it where the page has one. A popover has no bar to carry them.
private struct PanelHeader: View {
    let title: Text
    let back: (() -> Void)?
    let search: Binding<String>?
    let prompt: LocalizedStringKey
    /// A page without a search field opens with the keys on its title: else the popover gives them to the first
    /// text field down the page (the sleep timer's minutes in Listen) and scrolls the page to it.
    @FocusState private var holdsKeys: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let back {
                    Button(action: back) {
                        Label("Back", systemImage: "chevron.backward")
                            .labelStyle(.iconOnly)
                            .font(.title3.weight(.semibold))
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                }
                PanelTitle(title)
            }
            if let search {
                TextField(prompt, text: search)
                    .autocorrectionDisabled()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .focusable(search == nil)
        .focusEffectDisabled()
        .focused($holdsKeys)
        .defaultFocus($holdsKeys, search == nil)
        .onAppear { if search == nil { holdsKeys = true } }
    }
}

extension View {
    /// A list or form as a page of a reader panel: the popover's glass behind its sections, and above them the
    /// title, the way back (`back`) and the search field (`search`).
    func panelPage(_ title: Text, back: (() -> Void)? = nil, search: Binding<String>? = nil,
                   prompt: LocalizedStringKey = "") -> some View {
        scrollContentBackground(.hidden)
            // The list goes under the title with the soft edge every other panel has, never a darker band with a rim.
            #if !os(visionOS)
            .scrollEdgeEffectStyle(.soft, for: .top)
            #endif
            // No standing scroller on the glass: a Mac with a mouse draws a legacy one against the rows.
            .scrollIndicators(.never)
            // Opens at the top, as a menu would.
            .defaultScrollAnchor(.top)
            // A bar of its own: the list scrolls under the title with the system's soft edge, never through it.
            .safeAreaBar(edge: .top, spacing: 0) {
                PanelHeader(title: title, back: back, search: search, prompt: prompt)
            }
    }

    /// Follows the full height of a list's or form's content, its bars included, into `height`, so the panel can be
    /// as tall as its content (`panelFrame`).
    func panelHeight(_ height: Binding<CGFloat>) -> some View {
        onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
        } action: { _, new in
            height.wrappedValue = new
        }
    }

    /// The size of a panel made of a list or form: as tall as its content (`panelHeight`) until it has to scroll.
    /// The numbers are only clamps on the popover's ideal size.
    func panelFrame(height: CGFloat, idealWidth: CGFloat) -> some View {
        frame(minWidth: 300, idealWidth: idealWidth, maxWidth: .infinity,
              idealHeight: min(max(height, 160), PanelSize.tallest), maxHeight: .infinity)
    }
}
#endif
