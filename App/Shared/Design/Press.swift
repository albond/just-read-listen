import SwiftUI

// Every control answers the touch the moment it lands, and the whole of what looks like the control fires it.
// The controls floating over the page share one capsule of glass (`GlassControls`); buttons with no chrome of
// their own (rows, covers, tiles, swatches) use `PressableStyle`.

/// A row of controls floating over the page: one Liquid Glass capsule holding circular buttons.
struct GlassControls<Content: View>: View {
    var spacing: CGFloat = 2
    @ViewBuilder var content: Content
    /// The row is on screen (`glassShown`); away, it keeps its place and its buttons, but no glass.
    @Environment(\.glassShown) private var shown

    var body: some View {
        #if os(iOS) || os(macOS)
        GlassEffectContainer {
            styled
                .background {
                    if shown {
                        Color.clear.glassEffect(.regular, in: Capsule())
                            // A row that comes or goes (the reader's controls, Select mode, a strip) lights its
                            // glass in and out, never fading or sliding as a flat block.
                            .glassEffectTransition(.materialize)
                    }
                }
        }
        .contentShape(Capsule())
        #else
        styled
            .glassEffect(.regular, in: Capsule())
            .contentShape(Capsule())
        #endif
    }

    private var styled: some View {
        ControlStack(spacing: spacing) { content }
            .buttonStyle(GlassControlStyle())
            // A menu is drawn by the button style too, and opens on a tap.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(GlassControlLabelStyle())
            // Parts that are not symbols (a count, the lock) in the size of the symbols.
            .font(.title3)
            .environment(\.inGlassControls, true)
            .padding(4)
    }
}

/// Keeps a bar of `GlassControls` clear of the screen's sides, following the screen's corner radius.
struct ScreenCornerMargin: ViewModifier {
    /// The radius of the screen's corners (`ScreenCornerProbe`); 0 where it has none or it is not known.
    let corner: CGFloat
    /// The least gap, for a screen with square corners.
    var minimum: CGFloat = 16
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .padding(.horizontal, max(corner - height / 2, minimum))
    }
}

/// Reads the radius of the corners of the screen (or the window or sheet) the view lies in, for `ScreenCornerMargin`.
/// Placed behind a view that fills the screen; it reads the radius of the whole area, safe areas included.
struct ScreenCornerProbe: View {
    @Binding var radius: CGFloat

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { Self.radius(of: $0) } action: { value in
                if abs(radius - value) > 0.5 { radius = value }
            }
    }

    nonisolated private static func radius(of proxy: GeometryProxy) -> CGFloat {
        guard #available(iOS 27.0, macOS 27.0, tvOS 27.0, visionOS 27.0, *) else { return 0 }
        let safe = proxy.safeAreaInsets
        let whole = CGRect(x: -safe.leading, y: -safe.top, width: proxy.size.width + safe.leading + safe.trailing,
                           height: proxy.size.height + safe.top + safe.bottom)
        guard let radii = proxy.concentricCornerRadii(in: whole) else { return 0 }
        return max(radii.bottomLeading, radii.bottomTrailing)
    }
}

extension EnvironmentValues {
    /// Inside `GlassControls`: the buttons lie on one glass, so a switch that is on shows it as the accent's fill
    /// (`switchedOn`) and a caption carries no glass of its own (`GlassBar`).
    @Entry var inGlassControls = false
    /// A row of glass controls that is away (the reader's controls while reading) keeps its place, so a panel
    /// hanging from one of its buttons stays open, but takes its glass away: put back inside an animation, the
    /// glass lights up again (materializes), as the system's glass does, and its symbols fade in.
    @Entry var glassShown = true
    /// The control is a switch that is on (`switchedOn`).
    @Entry var controlSwitchedOn = false
}

/// A button on the glass of `GlassControls`: as wide as it is tall at least, its own circle of interactive glass
/// (one with the row's capsule until pressed), the accent's fill while it is a switch that is on, dimmed while it
/// cannot be used. Apple TV shows the remote's focus instead (`FocusLift`); visionOS lights it where the eyes rest.
struct GlassControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassControlBody(configuration: configuration)
    }
}

private struct GlassControlBody: View {
    let configuration: ButtonStyleConfiguration
    /// The side of one control: 48 pt that follow the text size, never under the 44 pt touch target.
    @ScaledMetric(relativeTo: .title3) private var base: CGFloat = 48 * TVSize.controls
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSwitchedOn) private var on
    @Environment(\.glassShown) private var shown
    @Environment(AppSettings.self) private var settings: AppSettings?

    var body: some View {
        let pressed = configuration.isPressed
        let accent = settings?.accent ?? .standard
        configuration.label
            .foregroundStyle(on ? AnyShapeStyle(accent.onFill) : Self.symbolStyle)
            .frame(minWidth: max(base, 44), minHeight: max(base, 44))
            .background {
                Capsule().fill(on ? AnyShapeStyle(accent.fill) : AnyShapeStyle(Color.clear))
            }
            // Away, the symbol fades while its glass goes (`glassShown`).
            .opacity(shown ? 1 : 0)
            .contentShape(Capsule())
            #if os(iOS) || os(macOS)
            .modifier(ShownGlass(glass: .regular.interactive(isEnabled), shape: Capsule()))
            #endif
            #if os(visionOS)
            // The control the eyes rest on lights up, as the system's own do.
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            #endif
            .opacity(isEnabled ? 1 : 0.4)
            #if os(tvOS)
            .modifier(FocusLift(kind: .control))
            #endif
            .animation(pressed ? nil : .snappy(duration: 0.2), value: pressed)
    }

    /// The symbols in the accent; visionOS draws them in white on its glass, which takes the light of the room.
    fileprivate static var symbolStyle: AnyShapeStyle {
        #if os(visionOS)
        AnyShapeStyle(.primary)
        #else
        AnyShapeStyle(.tint)
        #endif
    }
}

/// A control of `GlassControls` that is not a round symbol (the Listen strip's speed chip): its label as it is,
/// on a capsule of interactive glass, so a press lifts it out of the bar as a lens of its own, as the round
/// controls' circles do; at rest it melts into the row's capsule. Dimmed while it cannot be used. Apple TV and
/// visionOS have no interactive glass on the row and dim it while held (`PressableStyle`).
struct GlassChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        #if os(iOS) || os(macOS)
        GlassChipBody(configuration: configuration)
        #else
        PressableStyle().makeBody(configuration: configuration)
        #endif
    }
}

#if os(iOS) || os(macOS)
private struct GlassChipBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Capsule())
            .modifier(ShownGlass(glass: .regular.interactive(isEnabled), shape: Capsule()))
    }
}
#endif

#if os(iOS) || os(macOS) || os(tvOS)
/// Glass that is there while its row is on screen (`glassShown`) and goes while the row is away: taken away and put
/// back inside an animation, it dissolves and lights up again (materializes) instead of fading as a flat layer.
struct ShownGlass<S: Shape>: ViewModifier {
    let glass: Glass
    let shape: S
    @Environment(\.glassShown) private var shown

    func body(content: Content) -> some View {
        if shown {
            content.glassEffect(glass, in: shape)
        } else {
            content
        }
    }
}
#endif

/// How much larger the controls of a glass bar are drawn: Apple TV is seen from across the room.
enum TVSize {
    #if os(tvOS)
    static let controls: CGFloat = 1.5
    #else
    static let controls: CGFloat = 1
    #endif
}

/// A label on the glass of `GlassControls`: its symbol, with its short name under it while "Button labels" is on
/// (`CaptionedIcon`), in a square of the control's side, so every control of the row is one size whatever its
/// symbol (an ellipsis as much as a book). The name stays for VoiceOver either way.
struct GlassControlLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassControlLabel(configuration: configuration)
    }
}

private struct GlassControlLabel: View {
    let configuration: LabelStyleConfiguration
    /// The side of one control: 48 pt that follow the text size, never under the 44 pt touch target.
    @ScaledMetric(relativeTo: .title3) private var base: CGFloat = 48 * TVSize.controls
    @Environment(\.controlSwitchedOn) private var on
    @Environment(AppSettings.self) private var settings: AppSettings?

    var body: some View {
        let side = max(base, 44)
        // The symbol in proportion to its circle, as on a system glass button.
        CaptionedIcon(configuration: configuration, symbol: side * 0.42, width: side)
            .foregroundStyle(on ? AnyShapeStyle((settings?.accent ?? .standard).onFill) : GlassControlBody.symbolStyle)
            .frame(minWidth: side, minHeight: side)
    }
}

extension EnvironmentValues {
    /// The short name a control shows under its symbol (`CaptionedIcon`) where its title is too long for it.
    @Entry var controlCaption: String?
}

extension View {
    /// The short name shown under this control's symbol while "Button labels" is on; the title stays for VoiceOver.
    func controlCaption(_ caption: String) -> some View {
        environment(\.controlCaption, caption)
    }
}

/// The one way a button of a bar shows its symbol: with its short name under it while "Button labels" is on
/// (`AppSettings.buttonLabels`), else the symbol alone. The same on the reader's row, the player, the shelf's
/// Select bar and the Mac's reader toolbar, on every device. With the name, the symbol gives up a little of its
/// size, so the control keeps its height.
struct CaptionedIcon: View {
    let configuration: LabelStyleConfiguration
    /// The symbol's size; nil keeps the font around it.
    var symbol: CGFloat?
    /// The control's side, which a long name may stretch by half at most; nil lets the name take its own width.
    var width: CGFloat?
    @Environment(\.controlCaption) private var caption
    @Environment(AppSettings.self) private var settings: AppSettings?

    var body: some View {
        if settings?.buttonLabels ?? true {
            VStack(spacing: 1) {
                // The symbol keeps the title for VoiceOver; the name under it is for the eye only.
                Label(configuration)
                    .labelStyle(.iconOnly)
                    .font(symbol.map { .system(size: $0 * 0.82, weight: .medium) })
                    .imageScale(symbol == nil ? .small : .medium)
                    .contentTransition(.symbolEffect(.replace))
                Group {
                    if let caption { Text(caption) } else { configuration.title }
                }
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
                .accessibilityHidden(true)
            }
            .frame(maxWidth: width.map { $0 * 1.5 })
        } else {
            Label(configuration)
                .labelStyle(.iconOnly)
                .font(symbol.map { .system(size: $0, weight: .medium) })
                .contentTransition(.symbolEffect(.replace))
        }
    }
}

/// A button without chrome of its own that still shows the press: it dims while held, and a tile or a cover also
/// settles a little. Used in place of `.plain`, which shows nothing.
struct PressableStyle: ButtonStyle {
    enum Kind {
        /// Rows and text: dims while held.
        case dim
        /// Covers, tiles and swatches: settles a little and dims slightly.
        case shrink
    }

    var kind: Kind = .dim

    func makeBody(configuration: Configuration) -> some View {
        PressableBody(configuration: configuration, kind: kind)
    }
}

private struct PressableBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: PressableStyle.Kind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let pressed = configuration.isPressed
        configuration.label
            .opacity(pressed ? (kind == .dim ? 0.55 : 0.8) : (isEnabled ? 1 : 0.5))
            .scaleEffect(pressed && kind == .shrink && !reduceMotion ? 0.96 : 1)
            #if os(tvOS)
            .modifier(FocusLift(kind: kind == .shrink ? .lift : .row))
            #endif
            // Down at once, back up softly.
            .animation(pressed ? nil : .snappy(duration: 0.2), value: pressed)
            #if os(visionOS)
            // A cover or a row lights up where the eyes rest on it.
            .hoverEffect(.highlight)
            #endif
    }
}

#if os(tvOS)
/// The remote's focus on a button of our own style, as the system's buttons show it: a cover lifts toward the viewer
/// with a shadow under it; a row, a word or a control of a bar is lit and grows a little.
struct FocusLift: ViewModifier {
    enum Kind {
        /// A cover or a tile: lifts.
        case lift
        /// A row or a word: lit behind.
        case row
        /// A control of a glass bar: lit and larger.
        case control
    }

    let kind: Kind
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let grow = reduceMotion ? 1 : (kind == .lift ? 1.1 : kind == .control ? 1.15 : 1.03)
        content
            .padding(kind == .row ? 10 : 0)
            .background {
                if kind != .lift {
                    Capsule().fill(.white.opacity(focused ? 0.22 : 0))
                }
            }
            .scaleEffect(focused ? grow : 1)
            .shadow(color: .black.opacity(focused && kind == .lift ? 0.5 : 0), radius: 20, y: 16)
            .animation(.snappy(duration: 0.2), value: focused)
    }
}
#endif

extension ButtonStyle where Self == PressableStyle {
    /// A row or text button that dims while held.
    static var pressable: PressableStyle { PressableStyle() }
    /// A cover, tile or swatch that settles a little while held.
    static var pressableTile: PressableStyle { PressableStyle(kind: .shrink) }
}

#if !os(tvOS)
/// A group that opens in place, its name across the row and a chevron at the trailing edge that turns down while it
/// is open: the look a phone's lists give a disclosure group. The Mac's own puts a triangle before the name.
struct TrailingDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        TrailingDisclosureBody(configuration: configuration)
    }
}

private struct TrailingDisclosureBody: View {
    let configuration: DisclosureGroupStyleConfiguration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func set(_ open: Bool) -> KeyPress.Result {
        guard configuration.isExpanded != open else { return .ignored }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { configuration.isExpanded = open }
        return .handled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityAddTraits(configuration.isExpanded ? .isSelected : [])
            // → opens the group and ← closes it, as in a list.
            .onKeyPress(.rightArrow) { set(true) }
            .onKeyPress(.leftArrow) { set(false) }
            if configuration.isExpanded {
                configuration.content
                    // Out of the row, as the system's own group opens.
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}
#endif

extension View {
    /// Disclosure groups with their chevron at the trailing edge (`TrailingDisclosureStyle`), as a phone's lists
    /// draw them. Only the Mac needs it: there the system's group has a leading triangle; a phone's list already
    /// draws the chevron at the end and gives each item of an open group a row of its own.
    func trailingDisclosures() -> some View {
        #if os(macOS)
        disclosureGroupStyle(TrailingDisclosureStyle())
        #else
        self
        #endif
    }
}
