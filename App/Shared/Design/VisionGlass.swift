#if os(visionOS)
import SwiftUI

// visionOS has glass of its own: every window and ornament already stands on it. The Liquid Glass calls of iOS and
// the Mac are not there, so the names the shared views use are kept here and drawn with the system's glass material,
// and the views read the same on every device.

/// The kind of glass a part asks for. On visionOS it only says whether the part has glass at all and whether it
/// reacts to the eyes and the hand.
struct Glass: Equatable, Sendable {
    fileprivate var shown: Bool
    fileprivate var reacts = false

    static let regular = Glass(shown: true)
    static let clear = Glass(shown: true)
    static let identity = Glass(shown: false)

    func interactive(_ isEnabled: Bool = true) -> Glass {
        var glass = self
        glass.reacts = isEnabled
        return glass
    }

    func tint(_ color: Color?) -> Glass { self }
}

/// Glass shapes drawn together: visionOS draws each part's glass on its own, so the container only holds them.
struct GlassEffectContainer<Content: View>: View {
    private let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View { content }
}

extension View {
    /// The system's glass material in the shape. It is a material, not `glassBackgroundEffect`: that one shows the
    /// room behind the window, while a part floating over the page has to soften the page under it.
    /// In an ornament, outside the window, the part stands on the window's own glass (`glassBackgroundEffect`).
    func glassEffect(_ glass: Glass = .regular, in shape: some Shape) -> some View {
        modifier(GlassBackground(shown: glass.shown, shape: shape))
            .modifier(GlassReaction(reacts: glass.reacts, shape: shape))
    }
}

/// How a glass part comes and goes. visionOS draws its glass as a material that fades in and out with the part, so
/// the kinds are kept only for the shared views' names.
struct GlassEffectTransition: Equatable, Sendable {
    static let materialize = GlassEffectTransition()
    static let matchedGeometry = GlassEffectTransition()
    static let identity = GlassEffectTransition()
}

extension View {
    /// The part comes and goes with its view's own transition, a fade, as the material it stands on.
    func glassEffectTransition(_ transition: GlassEffectTransition) -> some View { self }
}

extension EnvironmentValues {
    /// The view hangs in an ornament outside the window, where nothing of the page lies under it.
    @Entry var onOrnament = false
}

private struct GlassBackground<S: Shape>: ViewModifier {
    let shown: Bool
    let shape: S
    @Environment(\.onOrnament) private var onOrnament

    func body(content: Content) -> some View {
        // Every shape the parts ask for (capsules, rounded rectangles) can be inset, as the window's glass needs.
        if onOrnament, shown, let insettable = shape as? any InsettableShape {
            Self.windowGlass(content, in: insettable)
        } else {
            content.background(.regularMaterial.opacity(shown ? 1 : 0), in: shape)
        }
    }

    private static func windowGlass(_ content: Content, in shape: some InsettableShape) -> AnyView {
        AnyView(content.glassBackgroundEffect(in: shape))
    }
}

/// A part that reacts lights up where the eyes rest on it, as the system's own buttons do.
private struct GlassReaction<S: Shape>: ViewModifier {
    let reacts: Bool
    let shape: S

    func body(content: Content) -> some View {
        content
            .contentShape(.hoverEffect, shape)
            .hoverEffect(.highlight, isEnabled: reacts)
    }
}

extension PrimitiveButtonStyle where Self == BorderedButtonStyle {
    /// A secondary button: on visionOS the bordered button is already drawn on glass.
    static var glass: BorderedButtonStyle { .bordered }
}

extension PrimitiveButtonStyle where Self == BorderedProminentButtonStyle {
    /// The main button: filled with the accent, as the prominent glass button is elsewhere.
    static var glassProminent: BorderedProminentButtonStyle { .borderedProminent }
}
#endif
