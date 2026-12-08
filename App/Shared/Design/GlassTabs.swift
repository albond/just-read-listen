import SwiftUI

/// A row of tabs for a glass surface: a track with the chosen tab marked by a capsule in the accent,
/// and a glass lens while touched.
struct GlassTabs<Value: Hashable>: View {
    /// The name of the choice, for accessibility.
    let title: LocalizedStringKey
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    /// The SF Symbol of each tab.
    let symbol: (Value) -> String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    /// The track's height with the symbols alone, and with the names under them.
    @ScaledMetric(relativeTo: .subheadline) private var height: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var labelledHeight: CGFloat = 50
    @ScaledMetric(relativeTo: .body) private var symbolBox: CGFloat = 22
    @State private var width: CGFloat = 0
    /// The width of the widest name, in the weight of the chosen tab (the wider one).
    @State private var widest: CGFloat = 0
    /// The finger while it is down. Reset by the system when the touch ends or is cancelled, so the lens never
    /// stays up.
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.4, bounce: 0.25)))
    private var touch: Touch?

    private struct Touch: Equatable {
        /// Along the track, from its left edge.
        var x: CGFloat
        /// Points per second across.
        var speed: CGFloat
    }

    init(_ title: LocalizedStringKey, selection: Binding<Value>, options: [Value], label: @escaping (Value) -> String,
         symbol: @escaping (Value) -> String) {
        self.title = title
        self._selection = selection
        self.options = options
        self.label = label
        self.symbol = symbol
    }

    var body: some View {
        #if os(tvOS) || os(visionOS)
        // No finger on Apple TV: the remote moves the focus across the system's segmented picker. visionOS has no
        // finger on the glass either: the eyes and a pinch work the system's picker, which lights where they rest
        // (the lens's picker stand-in has no true frame there for VoiceOver and Voice Control).
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #else
        glassBody
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder
    private var glassBody: some View {
        let track = labelled ? labelledHeight : max(height, 32)
        // The lens is the one glass shape here; in a container of its own it is drawn with the glass it lies on.
        GlassEffectContainer {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.05))
                if !reduceMotion {
                    Capsule().fill(Self.chosenFill)
                        .frame(width: segment, height: track - 2 * Self.inset)
                        .offset(x: capsuleX - segment / 2)
                }
                tabs
                if !reduceMotion { lens(height: track - 2 * Self.inset) }
            }
        }
        .frame(height: track)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background { measure }
        .contentShape(Capsule())
        .gesture(drag)
        #if os(macOS)
        // With keyboard navigation on, Tab reaches it and ← and → step through the tabs as they stand on screen.
        // On iPad, Full Keyboard Access works through the segmented picker below; a focusable view of its own
        // there would take the keyboard focus (and call up the on-screen keyboard) whenever a menu gives it back.
        .focusable(interactions: .activate)
        .onKeyPress(.leftArrow) { step(-1) }
        .onKeyPress(.rightArrow) { step(1) }
        #endif
        // The geometry is worked out left to right; a right-to-left language gets the tabs in reverse order.
        .environment(\.layoutDirection, .leftToRight)
        .sensoryFeedback(.selection, trigger: hovered) { old, new in
            guard let new else { return false }
            return new != (old ?? chosen)
        }
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
    #endif

    /// The tabs, each filling its share of the track: the symbol, and the name under it where the names fit. The tab
    /// chosen (or under the finger) is drawn in the accent with the filled symbol, the others in the primary colour.
    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(shown.indices, id: \.self) { index in
                let on = index == (hovered ?? chosen)
                VStack(spacing: 2) {
                    Image(systemName: symbol(shown[index]))
                        .font(.body.weight(on ? .semibold : .regular))
                        .symbolVariant(on ? .fill : .none)
                        .imageScale(.medium)
                        // One box for every symbol, so names under symbols of different heights stand on one line.
                        .frame(height: symbolBox)
                        // The bar is laid out left to right; a symbol that points (the list) follows the language.
                        .environment(\.layoutDirection, direction)
                    if labelled {
                        Text(label(shown[index]))
                            .font(Self.nameFont(on: on))
                            .lineLimit(1)
                            .environment(\.layoutDirection, direction)
                    }
                }
                .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .padding(.horizontal, Self.namePadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    // Reduce Motion: the capsule does not slide, it fades out here and in at the new tab.
                    if reduceMotion && index == chosen {
                        Capsule().fill(Self.chosenFill).transition(.opacity)
                    }
                }
                #if os(iOS) || os(visionOS)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                #endif
            }
        }
        .padding(Self.inset)
    }

    /// Every name, unseen, for the width of the widest.
    private var measure: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                Text(label(options[index])).font(Self.nameFont(on: true)).lineLimit(1).fixedSize()
            }
        }
        .fixedSize()
        .hidden()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widest = $0 }
        .accessibilityHidden(true)
    }

    /// The names show under the symbols when the widest fits its share of the track; until the track is measured,
    /// the symbols stand alone.
    private var labelled: Bool {
        widest > 0 && widest + 2 * Self.namePadding <= segment
    }

    private static func nameFont(on: Bool) -> Font { .caption.weight(on ? .semibold : .medium) }

    /// The glass lens: up while the finger is down, a little bigger than a tab, stretched along the way it moves.
    private func lens(height: CGFloat) -> some View {
        let up = touch != nil
        let stretch = min(abs(touch?.speed ?? 0) / 3000, 0.22)
        return Color.clear
            .frame(width: segment, height: height)
            // Clear glass: it lies over a glass panel, and the name under the finger must stay readable through it.
            .glassEffect(up ? .clear : .identity, in: .capsule)
            .scaleEffect(x: up ? 1.15 + stretch : 1, y: up ? 1.15 - stretch / 2 : 1)
            .offset(x: capsuleX - segment / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    #if !os(tvOS)
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($touch) { value, state, transaction in
                // It springs from the chosen tab to the finger on touch-down, then follows the finger closely.
                transaction.animation = state == nil
                    ? .spring(duration: 0.3, bounce: 0.3)
                    : .interactiveSpring(response: 0.28, dampingFraction: 0.78)
                state = Touch(x: value.location.x, speed: value.velocity.width)
            }
            .onEnded { value in
                guard !shown.isEmpty else { return }
                let picked = shown[index(at: value.location.x)]
                guard picked != selection else { return }
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.25)) {
                    selection = picked
                }
            }
    }
    #endif

    /// Moves the choice one tab left (-1) or right (1) on screen.
    private func step(_ by: Int) -> KeyPress.Result {
        guard !shown.isEmpty else { return .ignored }
        let next = min(max(chosen + by, 0), shown.count - 1)
        guard next != chosen else { return .handled }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.25)) {
            selection = shown[next]
        }
        return .handled
    }

    // MARK: Geometry, left to right

    /// The gap between the track's edge and the capsule.
    private static var inset: CGFloat { 3 }
    /// The room kept on each side of a name within its tab.
    private static var namePadding: CGFloat { 4 }
    /// The chosen tab's capsule: a wash of the accent, a fill rather than glass, as it lies on glass.
    private static var chosenFill: some ShapeStyle { .tint.opacity(0.16) }

    /// The options as they stand from left to right.
    private var shown: [Value] { direction == .rightToLeft ? options.reversed() : options }
    private var chosen: Int { shown.firstIndex(of: selection) ?? 0 }
    /// The tab under the finger while it is down.
    private var hovered: Int? { touch.map { index(at: $0.x) } }

    private var segment: CGFloat {
        guard !shown.isEmpty else { return 0 }
        return max(0, width - 2 * Self.inset) / CGFloat(shown.count)
    }

    private func center(_ index: Int) -> CGFloat { Self.inset + segment * (CGFloat(index) + 0.5) }

    private func index(at x: CGFloat) -> Int {
        guard segment > 0 else { return chosen }
        return min(max(Int((x - Self.inset) / segment), 0), shown.count - 1)
    }

    /// The middle of the capsule and the lens: under the finger (kept on the track) while it is down, else on the
    /// chosen tab.
    private var capsuleX: CGFloat {
        guard let touch, !shown.isEmpty else { return center(chosen) }
        return min(max(touch.x, center(0)), center(shown.count - 1))
    }
}
