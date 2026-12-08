import Observation
import ReaderLayout
import SwiftUI

/// What kind of screen the reader is on, and on a foldable whether it is open: with the size of the reading area
/// this names the situation whose margins and columns apply (`LayoutKey`).
@Observable
final class DeviceShape {
    static let shared = DeviceShape()

    /// How the foldable is held; `.none` on anything that does not fold, or before the hinge has been heard from.
    private(set) var posture: FoldPosture = .none

    /// The kind of screen by the system's idiom alone.
    static var idiom: DeviceClass {
        #if os(macOS)
        .mac
        #else
        switch UIDevice.current.userInterfaceIdiom {
        // A visionOS window is resized by hand like an iPad's and reads by the same situations.
        case .pad, .vision: .pad
        case .mac: .mac
        default: .phone
        }
        #endif
    }

    var device: DeviceClass { posture == .none ? Self.idiom : .duo }

    /// The foldable stands half open on its inner screen, and has for a moment: the reader keeps a layout of its own
    /// for it. Its controls and fold stay those of an open device (`posture`).
    private(set) var halfOpen = false
    @ObservationIgnored private var halfOpenWait: Task<Void, Never>?
    /// How long the hinge stays part open before it counts as half open: opening or shutting passes through it.
    static let halfOpenSettle: Duration = .milliseconds(600)

    /// The situation for a reading area of `area`.
    func key(for area: CGSize, previous: LayoutKey? = nil) -> LayoutKey {
        LayoutKey(device: device, posture: posture == .open && halfOpen ? .half : posture, area: area, previous: previous)
    }

    #if os(iOS)
    /// Takes the hinge's news. A half-open device reads on whichever screen the system lit: the inner one is
    /// close to square, the outer one as long as a phone's.
    @available(iOS 27.1, *)
    fileprivate func hinge(_ status: UIHinge.Status?, screen: CGSize) {
        let new: FoldPosture
        var part = false
        switch status {
        case .closed?: new = .closed
        case .fullyOpen?: new = .open
        case .partiallyOpen?:
            let long = max(screen.width, screen.height), short = max(min(screen.width, screen.height), 1)
            new = long / short < 1.5 ? .open : .closed
            part = new == .open
        default:
            // Not known yet, or the reader left the screen that reports it: what was last known stays. A device
            // without a hinge never reports one, and stays judged by its idiom.
            new = posture
            part = halfOpen || halfOpenWait != nil
        }
        if new != posture { posture = new }
        if !part {
            halfOpenWait?.cancel()
            halfOpenWait = nil
            if halfOpen { halfOpen = false }
        } else if !halfOpen, halfOpenWait == nil {
            halfOpenWait = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.halfOpenSettle)
                guard let self, !Task.isCancelled else { return }
                halfOpenWait = nil
                halfOpen = true
            }
        }
    }
    #endif
}

#if os(iOS)
/// An invisible view that listens to the hinge of a foldable and tells `DeviceShape`, and finds where the fold
/// crosses the view: the system reserves that band as a region where content should divide in two. On a device
/// without a hinge, or before iOS 27.1, it does nothing and reports no fold.
struct HingeWatcher: UIViewRepresentable {
    /// The fold across this view, from its left edge; nil where nothing folds or the fold runs across the view.
    var fold: (Fold?) -> Void = { _ in }

    func makeUIView(context: Context) -> Watcher {
        let view = Watcher()
        view.isUserInteractionEnabled = false
        view.report = fold
        if #available(iOS 27.1, *) {
            view.addInteraction(UIHingeInteraction { [weak view] _, update in
                let screen = view?.window?.windowScene?.screen.bounds.size ?? .zero
                DeviceShape.shared.hinge(update.hinge?.status, screen: screen)
                view?.setNeedsLayout()
            })
        }
        return view
    }

    func updateUIView(_ view: Watcher, context: Context) {
        view.report = fold
    }

    final class Watcher: UIView {
        var report: ((Fold?) -> Void)?
        private var last: Fold??

        override func layoutSubviews() {
            super.layoutSubviews()
            send()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            send()
        }

        private func send() {
            guard window != nil else { return }
            var found: Fold?
            if #available(iOS 27.1, *) {
                // A band taller than wide, from top to bottom of the view: the fold of an open device held so the
                // pages lie side by side. Lying flat the fold is reserved but not active: the crease alone is kept
                // clear. Half open it is active, and its margins for touch are kept clear too.
                found = reservedRegions(kind: .division, options: .includeInactive)
                    .filter { $0.frame.height > $0.frame.width && $0.frame.height >= bounds.height * 0.5 }
                    .map { region in
                        let band = region.isActive ? region.frame : region.frame.inset(by: region.margins)
                        return Fold(minX: band.minX, maxX: band.maxX)
                    }
                    .first
            }
            guard last != .some(found) else { return }
            last = .some(found)
            let report = report
            Task { @MainActor in report?(found) }
        }
    }
}
#endif

/// The reader's status line under the text, and the watch on the reading area: its size, the kind of screen and the
/// fold are reported to the window's geometry (`WindowGeometry`), which settles them into the situation whose margins
/// and columns apply and decides whether two columns fit. Nothing here writes a setting: each window keeps its own.
struct StatusAndSituation: ViewModifier {
    let model: ReaderModel
    /// Whether the status line shows; a spread carries its own footers.
    let status: Bool
    let geometry: WindowGeometry
    @Binding var area: CGSize

    @Environment(AppSettings.self) private var settings
    @Environment(\.readerControls) private var controls
    /// The reading area with the strip at the top counted in: it does not change when the bars come and go, so the
    /// situation is judged from it.
    @State private var shapeArea: CGSize = .zero
    /// Where the fold of an open foldable crosses the reading area.
    @State private var fold: Fold?
    /// The hinge has been heard from (a device without one counts as heard): until then the first geometry waits,
    /// briefly, so a foldable never lays out for a fold it does not have.
    @State private var foldReported: Bool = {
        #if os(iOS)
        false
        #else
        true
        #endif
    }()

    func body(content: Content) -> some View {
        content
            // The committed fold: the text is laid out for the geometry the window settled on.
            .environment(\.readerFold, geometry.key == nil ? fold : geometry.fold)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // On a shut foldable the status line stands at the foot of the column on the right edge.
                if status, controls == .bottom { StatusLine(model: model) }
            }
            .overlay(alignment: .bottom) {
                // With the status line at the side, paper still covers the strip under the text by the home
                // indicator, so the text ends on a clean edge as it does above the status line.
                if status, controls == .side {
                    GeometryReader { proxy in
                        settings.readerTheme.paper
                            .frame(height: proxy.safeAreaInsets.bottom)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .offset(y: proxy.safeAreaInsets.bottom)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { update($0) }
            .background {
                // Spread to the top of the window, as the text itself is: the navigation bar showing or hiding
                // leaves this size alone.
                Color.clear
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        shapeArea = size
                        update(area)
                    }
                    #if os(iOS) || os(visionOS)
                    .ignoresSafeArea(.container, edges: .top)
                    #endif
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onChange(of: DeviceShape.shared.posture) { update(area) }
            .onChange(of: DeviceShape.shared.halfOpen) { update(area) }
            .onChange(of: fold) { update(area) }
            .onChange(of: foldReported) { update(area) }
            #if os(iOS)
            .background {
                HingeWatcher { found in
                    fold = found
                    foldReported = true
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            #endif
            .background { ResizeWatcher(geometry: geometry).allowsHitTesting(false).accessibilityHidden(true) }
    }

    private func update(_ size: CGSize) {
        if area != size { area = size }
        guard size.width > 0, size.height > 0 else { return }
        let shape = shapeArea.width > 0 && shapeArea.height > 0 ? shapeArea : size
        geometry.report(.init(area: size, shape: shape, fold: fold, posture: DeviceShape.shared.posture,
                              halfOpen: DeviceShape.shared.halfOpen), complete: foldReported)
    }
}

extension EnvironmentValues {
    /// The height kept clear at the top of the reader's own window: the status bar and sensor housing on iOS,
    /// nothing on the Mac. Set by the reader from its window (`TopInsetProbe`), so each window has its own.
    @Entry var readerTopInset: CGFloat = 0
    /// The reader's side panel is open over the text: the text leaves the keyboard to it.
    @Entry var readerPanelOpen = false
    /// Where the fold of an open foldable crosses the reading area, from its left edge; nil where nothing folds.
    @Entry var readerFold: Fold? = nil
    /// Where the reader's own controls go: along the bottom, or in a column on the right edge of a shut foldable.
    @Entry var readerControls: ControlPlacement = .bottom
    /// Where the reader's bars stand while they are away, in the window's coordinates: the band of the top bar and
    /// the row along the bottom. A tap there brings the controls back instead of turning or scrolling the text
    ///. Empty while the controls are shown, or where no bar lies over the text.
    @Entry var readerHiddenBars: [CGRect] = []
}

extension [CGRect] {
    /// Whether a tap at `point` in a view whose top-left corner stands at `origin` in the window lands where a
    /// hidden bar stands.
    func holds(_ point: CGPoint, from origin: CGPoint) -> Bool {
        let inWindow = CGPoint(x: point.x + origin.x, y: point.y + origin.y)
        return contains { $0.contains(inWindow) }
    }
}

#if os(iOS) || os(visionOS)
/// An invisible view spread over the reader's window that reports the window's top inset (the largest for its
/// shape, see `LayoutMemory`) whenever the window or its insets change. It measures the window it is
/// in, never another scene's, and reports only changes, so reading the inset costs nothing per frame.
struct TopInsetProbe: UIViewRepresentable {
    @Binding var inset: CGFloat

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.report = { value in
            Task { @MainActor in if abs(inset - value) > 0.5 { inset = value } }
        }
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.report = { value in
            Task { @MainActor in if abs(inset - value) > 0.5 { inset = value } }
        }
    }

    final class Probe: UIView {
        var report: ((CGFloat) -> Void)?
        private var last: CGFloat = -1

        override func didMoveToWindow() {
            super.didMoveToWindow()
            send()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            send()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            send()
        }

        private func send() {
            guard let window else { return }
            let value = LayoutMemory.shared.topInset(of: window)
            guard abs(value - last) > 0.5 else { return }
            last = value
            report?(value)
        }
    }
}
#endif

#if os(iOS) || os(visionOS)
/// Tells once that a finger touched the window: anything at all, the controls, a bar, the page. It watches from
/// the window itself and lets every touch through untouched (it never begins, so it never holds up a control).
/// The reader uses it to leave the controls alone once they are in use: hiding them on a timer under a menu just
/// opened from them would leave that menu without the button it came from.
struct FirstTouchWatcher: UIViewRepresentable {
    let touched: () -> Void

    func makeUIView(context: Context) -> Watcher {
        let view = Watcher()
        view.isUserInteractionEnabled = false
        view.touched = touched
        return view
    }

    func updateUIView(_ view: Watcher, context: Context) {
        view.touched = touched
    }

    static func dismantleUIView(_ view: Watcher, coordinator: ()) {
        view.detach()
    }

    final class Watcher: UIView {
        var touched: (() -> Void)?
        /// Told already: later touches are let by without a word.
        private var fired = false
        private var recognizer: Recognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window, !fired else { return }
            let recognizer = Recognizer { [weak self] in
                guard let self, !fired else { return }
                fired = true
                touched?()
            }
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
        }
    }

    /// Sees a touch land and gives up at once, so every other recogniser and control gets it as if it were not there.
    final class Recognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        private let landed: () -> Void

        init(landed: @escaping () -> Void) {
            self.landed = landed
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
            landed()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif
