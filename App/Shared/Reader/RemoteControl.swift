#if os(tvOS)
import SwiftUI

/// The bare reading surface handles page turns and opens the controls. Overlays receive native focus instead.
struct RemoteControl: ViewModifier {
    let move: (MoveCommandDirection) -> Void
    let select: () -> Void
    let back: () -> Void
    /// Nothing is over the page: the controls are away, and no sheet, panel, card, alert, question or note covers it.
    let textBare: Bool
    @State private var pendingTurn: Int? = nil

    func body(content: Content) -> some View {
        content
            .environment(\.remote, RemoteTarget(move: move, select: select, back: back, textBare: textBare,
                                               pendingTurn: $pendingTurn))
            .onChange(of: textBare) { _, bare in if !bare { pendingTurn = nil } }
            .onDisappear { pendingTurn = nil }
    }
}

/// The remote's moves and select, for the reading surface that has the focus.
struct RemoteTarget {
    var move: (MoveCommandDirection) -> Void = { _ in }
    var select: () -> Void = {}
    var back: () -> Void = {}
    var textBare = true
    // Keep the last press across chapter changes while the page is turning.
    var pendingTurn: Binding<Int?> = .constant(nil)
}

extension EnvironmentValues {
    @Entry var remote = RemoteTarget()
    /// The shelf shows something over the open book (`ShelfView.overReader`): a card, a question or the choice of
    /// where to continue. The page lets the remote go to it.
    @Entry var overReader = false
}

extension View {
    /// A card, a banner or a strip of buttons over the shelf or the open book on Apple TV: it takes the remote's
    /// focus on `focus` when it comes (the page under it has let it go, `RemoteControl`), and Back answers `back` (its
    /// way to put it away, or nothing for a question that must be answered) rather than leaving the book or the app.
    /// With `up`, the focus moved up out of it does what up does on the bare page: it brings up the controls.
    func takesRemote(_ focus: FocusState<Bool>.Binding, back: @escaping () -> Void, up: (() -> Void)? = nil) -> some View {
        self
            .focusSection()
            .defaultFocus(focus, true)
            .onAppear { focus.wrappedValue = true }
            .onExitCommand(perform: back)
            .overlay(alignment: .top) {
                // Above it, so the focus engine finds it going up from any of its top buttons.
                if let up { UpCatcher(up: up).alignmentGuide(.top) { $0[.bottom] } }
            }
    }
}

/// An empty line over a strip of buttons on the page, as far above the strip as the strip is tall: nothing else
/// above the strip can take the remote's focus (the page under it has let it go), so the focus moved up lands here,
/// and that brings up the controls. Kept clear of the strip, so a button the focus lifts never covers it and left
/// and right stay on the strip.
private struct UpCatcher: View {
    let up: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 1)
                .focusable()
                .focused($focused)
                .onChange(of: focused) { _, now in if now { up() } }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}
#endif
