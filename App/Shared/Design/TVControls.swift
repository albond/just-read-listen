#if os(tvOS)
import SwiftUI

// Apple TV has no disclosure groups, steppers, sliders, keyboard shortcuts or pointer hover. These stand in for
// them there, with the same names and initializers, so the shared screens build unchanged: a group opens with a
// press, a stepper moves by a step with − and + buttons the remote's focus reaches, a slider shows its value as a
// bar, and shortcuts and hover do nothing. They exist on Apple TV only; every other system keeps the system's own.

/// A group that opens in place with a press of the remote.
struct DisclosureGroup<Label: View, Content: View>: View {
    @State private var openHere = false
    private let isExpanded: Binding<Bool>?
    private let label: Label
    private let content: Content

    init(isExpanded: Binding<Bool>? = nil, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.isExpanded = isExpanded
        self.content = content()
        self.label = label()
    }

    private var open: Bool { isExpanded?.wrappedValue ?? openHere }

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                if let isExpanded { isExpanded.wrappedValue.toggle() } else { openHere.toggle() }
            }
        } label: {
            HStack {
                label.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(open ? .isSelected : [])
        if open { content }
    }
}

extension DisclosureGroup where Label == Text {
    init(_ titleKey: LocalizedStringKey, isExpanded: Binding<Bool>? = nil, @ViewBuilder content: () -> Content) {
        self.init(isExpanded: isExpanded, content: content) { Text(titleKey) }
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, isExpanded: Binding<Bool>? = nil, @ViewBuilder content: () -> Content) {
        self.init(isExpanded: isExpanded, content: content) { Text(title) }
    }
}

/// A value moved a step at a time with − and + buttons.
struct Stepper<Label: View>: View {
    private let label: Label
    private let increment: () -> Void
    private let decrement: () -> Void
    private let canIncrement: Bool
    private let canDecrement: Bool

    init(@ViewBuilder label: () -> Label, onIncrement: (() -> Void)?, onDecrement: (() -> Void)?) {
        self.label = label()
        increment = onIncrement ?? {}
        decrement = onDecrement ?? {}
        canIncrement = onIncrement != nil
        canDecrement = onDecrement != nil
    }

    init<V: Strideable>(value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1, @ViewBuilder label: () -> Label) {
        self.label = label()
        increment = { value.wrappedValue = min(value.wrappedValue.advanced(by: step), range.upperBound) }
        decrement = { value.wrappedValue = max(value.wrappedValue.advanced(by: -step), range.lowerBound) }
        canIncrement = value.wrappedValue < range.upperBound
        canDecrement = value.wrappedValue > range.lowerBound
    }

    var body: some View {
        HStack(spacing: 24) {
            label.frame(maxWidth: .infinity, alignment: .leading)
            StepButtons(decrement: decrement, increment: increment, canDecrement: canDecrement, canIncrement: canIncrement)
        }
    }
}

extension Stepper where Label == Text {
    init<V: Strideable>(_ titleKey: LocalizedStringKey, value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1) {
        self.init(value: value, in: range, step: step) { Text(titleKey) }
    }

    @_disfavoredOverload
    init<S: StringProtocol, V: Strideable>(_ title: S, value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1) {
        self.init(value: value, in: range, step: step) { Text(title) }
    }
}

/// A value in a range, shown as a bar. The remote has nothing to drag: the app's stepped sliders carry their own −
/// and + buttons beside it, a book of pages turns with the remote, and VoiceOver adjusts it a step at a time.
struct Slider<Label: View, ValueLabel: View>: View {
    private let value: Binding<Double>
    private let range: ClosedRange<Double>
    private let step: Double
    private let editingChanged: (Bool) -> Void
    private let label: Label
    private let minimumLabel: ValueLabel
    private let maximumLabel: ValueLabel

    init<V: BinaryFloatingPoint>(value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1,
                                 @ViewBuilder label: () -> Label, @ViewBuilder minimumValueLabel: () -> ValueLabel,
                                 @ViewBuilder maximumValueLabel: () -> ValueLabel,
                                 onEditingChanged: @escaping (Bool) -> Void = { _ in }) where V.Stride: BinaryFloatingPoint {
        self.value = Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = V($0) })
        self.range = Double(range.lowerBound)...Double(range.upperBound)
        // Without a step of its own, a twentieth of the range at a time.
        let span = Double(range.upperBound - range.lowerBound)
        self.step = step == 1 && span > 40 ? span / 20 : Double(step)
        editingChanged = onEditingChanged
        self.label = label()
        minimumLabel = minimumValueLabel()
        maximumLabel = maximumValueLabel()
    }

    private var fraction: Double {
        let span = range.upperBound - range.lowerBound
        return span > 0 ? (value.wrappedValue - range.lowerBound) / span : 0
    }

    private func move(_ steps: Double) {
        let moved = min(max(value.wrappedValue + steps * step, range.lowerBound), range.upperBound)
        guard moved != value.wrappedValue else { return }
        editingChanged(true)
        value.wrappedValue = moved
        editingChanged(false)
    }

    var body: some View {
        HStack(spacing: 20) {
            label
            minimumLabel
            ProgressView(value: fraction).frame(minWidth: 160)
            maximumLabel
        }
        .accessibilityElement(children: .combine)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(1)
            case .decrement: move(-1)
            @unknown default: break
            }
        }
    }
}

extension Slider where Label == EmptyView, ValueLabel == EmptyView {
    init<V: BinaryFloatingPoint>(value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1,
                                 onEditingChanged: @escaping (Bool) -> Void = { _ in }) where V.Stride: BinaryFloatingPoint {
        self.init(value: value, in: range, step: step, label: { EmptyView() }, minimumValueLabel: { EmptyView() },
                  maximumValueLabel: { EmptyView() }, onEditingChanged: onEditingChanged)
    }
}

/// The − and + of a stepper or slider.
private struct StepButtons: View {
    let decrement: () -> Void
    let increment: () -> Void
    let canDecrement: Bool
    let canIncrement: Bool

    var body: some View {
        HStack(spacing: 12) {
            Button("Decrease", systemImage: "minus", action: decrement).disabled(!canDecrement)
            Button("Increase", systemImage: "plus", action: increment).disabled(!canIncrement)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
    }
}

/// A keyboard shortcut: none on Apple TV.
struct KeyboardShortcut {
    static let defaultAction = KeyboardShortcut()
    static let cancelAction = KeyboardShortcut()
}

/// One choice on a card of Apple TV's choices (the bar's App look, Sort, the cover sizes): its name across the row
/// and a tick at its end when it is the one in use, as a menu's picker marks it. An inline picker on Apple TV marks
/// nothing, so the cards draw their own rows.
struct TVChoiceRow: View {
    let title: Text
    var systemImage: String?
    let chosen: Bool
    let action: () -> Void

    init<S: StringProtocol>(_ title: S, systemImage: String? = nil, chosen: Bool, action: @escaping () -> Void) {
        self.title = Text(title)
        self.systemImage = systemImage
        self.chosen = chosen
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack {
                if let systemImage {
                    Label { title } icon: { Image(systemName: systemImage) }
                } else {
                    title
                }
                Spacer(minLength: 16)
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .opacity(chosen ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
        // The name and the tick in the text's colour, as the system's own rows, not in the accent a button takes.
        .tint(Color.primary)
        .accessibilityLabel(title)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

extension View {
    func keyboardShortcut(_ shortcut: KeyboardShortcut) -> some View { self }

    func keyboardShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View { self }

    /// No pointer hovers on Apple TV.
    func onHover(perform action: @escaping (Bool) -> Void) -> some View { self }

    /// A panel that hangs from its button elsewhere comes up as a sheet on Apple TV.
    func popover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge? = nil,
                                @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, content: content)
    }

    /// No swipes on Apple TV: the same actions are in the row's context menu, which a long press of select opens.
    func swipeActions<Actions: View>(edge: HorizontalEdge = .trailing, allowsFullSwipe: Bool = true,
                                     @ViewBuilder content: () -> Actions) -> some View { self }
}
#endif
