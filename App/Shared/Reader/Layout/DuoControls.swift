import Observation
import ReaderCore
import ReaderLayout
import SwiftUI

/// "Controls: Right / Bottom" for a shut foldable: where the reader's own controls go on its outer screen. Right
/// by default, as the shut screen has room at its side. Kept on this device only, never synced.
@Observable
final class DuoControls {
    static let shared = DuoControls()

    static let key = "duoControls"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        placement = defaults.string(forKey: Self.key).flatMap(ControlPlacement.init(rawValue:)) ?? .side
    }

    var placement: ControlPlacement {
        didSet { defaults.set(placement.rawValue, forKey: Self.key) }
    }

    /// Where the controls go for a window of `size` in the posture the device is in now.
    func placement(for window: CGSize) -> ControlPlacement {
        ControlPlacement.choose(posture: DeviceShape.shared.posture, window: window, preferred: placement)
    }
}

/// The choice of "Controls: Right / Bottom", shown only while the device is a shut foldable.
struct DuoControlsPicker: View {
    @Bindable private var choice = DuoControls.shared

    var body: some View {
        if DeviceShape.shared.posture == .closed {
            Picker("Controls", selection: $choice.placement) {
                Text("Right").tag(ControlPlacement.side)
                Text("Bottom").tag(ControlPlacement.bottom)
            }
        }
    }
}

/// A row of controls along the bottom, or a column of them on the side: the same controls in the same order.
struct ControlStack<Content: View>: View {
    var spacing: CGFloat = 2
    @ViewBuilder var content: Content
    @Environment(\.readerControls) private var controls

    var body: some View {
        let layout = controls == .side ? AnyLayout(VStackLayout(spacing: spacing)) : AnyLayout(HStackLayout(spacing: spacing))
        layout { content }
    }
}

/// Places a column of controls at the right edge of a shut foldable's screen, at the bottom, in the strip the
/// system keeps for its bars there; the text beside it is never covered. Without such a strip the column stands
/// at the right edge of the view. The column is as wide as its content; the strip only centres it.
struct SideRail<Content: View>: View {
    /// Room left free under the column, scaled with the text size.
    var bottom: CGFloat = 0
    /// Told how much room the column takes beside the text: nothing while it stands in the system's strip, its
    /// own width and gap where it stands at the edge of the view, so the text can keep clear of it.
    var overText: ((CGFloat) -> Void)? = nil
    /// Told where the column stands, in the window's coordinates: from its left edge to the window's right edge,
    /// top to foot. While the controls are away a tap there brings them back rather than moving the text.
    var column: ((CGRect) -> Void)? = nil
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { proxy in
            let strip = proxy.safeAreaInsets.trailing
            // Read here, not in the transform below: that runs off the main thread and must not hold the proxy.
            let view = proxy.frame(in: .global)
            content
                .environment(\.sideRailLength, proxy.size.height)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    overText?(strip > 0 ? 0 : width + 6)
                }
                .onGeometryChange(for: CGRect.self) { item in
                    let left = strip > 0 ? view.maxX : view.maxX - item.size.width - 6
                    let far: CGFloat = 100_000
                    return CGRect(x: left, y: -far, width: far, height: 2 * far)
                } action: { column?($0) }
                .onChange(of: strip > 0) { _, inStrip in if inStrip { overText?(0) } }
                .frame(width: strip > 0 ? strip : nil)
                .padding(.trailing, strip > 0 ? 0 : 6)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomTrailing)
                .padding(.bottom, bottom)
                .offset(x: strip)
        }
    }
}

extension EnvironmentValues {
    /// The height of the column on the right edge that controls stand in, for those that stretch along it.
    @Entry var sideRailLength: CGFloat = 0
}

/// The status line of a shut foldable, upright in the column on the right edge: the share read, the chapter's
/// number, the battery and the clock, one under the other. The chapter's name has no room there.
struct SideStatus: View {
    let model: ReaderModel
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let items = settings.statusLine
        VStack(spacing: 4) {
            if items.contains(.chapterNumber) { Text("\(model.chapter + 1)/\(model.chapters.count)") }
            if items.contains(.page), let page = model.pageLabel { Text(page.text) }
            if items.contains(.percent) { Text(ReadPercent.text(model.progress)) }
            if items.contains(.battery), let level = StatusLine.battery { Text(level, format: .percent.precision(.fractionLength(0))) }
            if items.contains(.time) {
                TimelineView(.everyMinute) { context in Text(context.date, format: .dateTime.hour().minute()) }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .foregroundStyle(settings.readerTheme.ink.opacity(0.5))
        .padding(.bottom, 12)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Lays a sheet out across the sheet's own width, the bar at its top and its bottom bar included. A screen that
    /// keeps a strip at its side for the system (the camera and the status bar of a shut foldable) would otherwise
    /// narrow everything in a sheet by that strip, though the sheet itself spans it and covers it. Where nothing
    /// keeps such a strip, nothing changes.
    func sheetWidth() -> some View {
        #if os(iOS) || os(visionOS)
        background { SheetSideInsets().allowsHitTesting(false).accessibilityHidden(true) }
        #else
        self
        #endif
    }
}

#if os(iOS) || os(visionOS)
/// An invisible view inside a sheet that takes the window's side insets off the sheet's own controller, so every
/// view in the sheet (navigation bar, list, bottom bar) is laid out across the whole sheet.
private struct SheetSideInsets: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.setNeedsLayout() }

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Every controller from this view up to the one the sheet presents: a navigation stack in the sheet
            // has controllers of its own, each of which gets the window's side insets.
            var controllers: [UIViewController] = []
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let found = next as? UIViewController {
                    controllers.append(found)
                    if found.presentingViewController != nil, found.parent == nil { break }
                }
                responder = next
            }
            guard controllers.last?.presentingViewController != nil else { return }
            for controller in controllers {
                let insets = controller.view.safeAreaInsets, added = controller.additionalSafeAreaInsets
                // What the window gives this controller at its sides, without what was taken off before.
                let left = insets.left - added.left, right = insets.right - added.right
                guard abs(added.left + left) > 0.5 || abs(added.right + right) > 0.5 else { continue }
                controller.additionalSafeAreaInsets.left = -left
                controller.additionalSafeAreaInsets.right = -right
            }
        }
    }
}
#endif

extension View {
    /// A sheet's title, centred in its bar on every screen. Where the system would otherwise set an inline title at
    /// the leading edge next to the buttons (a shut foldable), it stays in the middle, as on an iPhone.
    func sheetTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title).modifier(CentredTitle(text: Text(title)))
    }

    /// A title that is already words to show (a book's name, a string looked up before). Disfavoured, as SwiftUI's
    /// own `Text` initialiser is: a literal picks the localised overload above, never this one.
    @_disfavoredOverload
    func sheetTitle<S: StringProtocol>(_ title: S) -> some View {
        navigationTitle(title).modifier(CentredTitle(text: Text(title)))
    }
}

private struct CentredTitle: ViewModifier {
    let text: Text

    func body(content: Content) -> some View {
        #if os(macOS)
        // The Mac would set the title at the leading edge of the sheet's bar, out of line with both the middle and
        // the content, and its sheet has no middle place in the bar: the title stands in the middle above the content,
        // in place of the system's own.
        content
            .toolbar(removing: .title)
            .safeAreaBar(edge: .top, spacing: 0) {
                text.font(.headline).lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            }
        #else
        content.toolbar {
            ToolbarItem(placement: .principal) {
                text.font(.headline).lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
            }
        }
        #endif
    }
}
