import Observation
import ReaderLayout
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One reader window's geometry: its `LayoutKey`, reading area and fold, and whether a change is still settling.
@MainActor
@Observable
final class WindowGeometry {
    /// What the window reports: the reading area, the area with the top strip counted in (the situation is judged
    /// from it), the fold across the area and the posture of a foldable.
    nonisolated struct Inputs: Equatable, Sendable {
        var area: CGSize
        var shape: CGSize
        var fold: Fold?
        var posture: FoldPosture
        /// The foldable stands half open on its inner screen (`DeviceShape.halfOpen`): a situation of its own.
        var halfOpen = false
    }

    /// The situation the window is in; nil until the first commit.
    private(set) var key: LayoutKey?
    /// The reading area the text is laid out for.
    private(set) var area: CGSize = .zero
    /// The fold the text is laid out for.
    private(set) var fold: Fold?
    /// Counts commits; a text view lays out again when it changes.
    private(set) var generation = 0
    /// A change waits to be committed: the text views keep the page they show.
    private(set) var isPending = false
    /// The last commit is final: settled for sure, so what is laid out for it may be stored and pinned.
    /// A provisional one is shown, never stored.
    @ObservationIgnored private(set) var isFinal = false
    /// Counts provisional commits that turned final with nothing on screen changing: what the text views laid out for
    /// the provisional commit is told to the page index again, now as final, so it is stored and pinned (a commit is
    /// final after 1 s of quiet). A final commit that changes the layout bumps `generation` instead.
    private(set) var settledWithoutChange = 0

    @ObservationIgnored private var settle: SettleController<Inputs>
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let clock = ContinuousClock()
    @ObservationIgnored private let start: ContinuousClock.Instant
    /// The window whose Text settings are open: the situation those settings edit is its own, so no other window
    /// names its situation in the settings meanwhile.
    static weak var editing: WindowGeometry?
    /// Whether the window fills its screen; told by the window itself (`ResizeWatcher`). The situation a window of
    /// this kind last settled on is where a new one starts.
    @ObservationIgnored var kind: WindowKind = .free

    init(timing: SettleTiming = WindowGeometry.defaultTiming) {
        settle = SettleController(timing: timing)
        start = clock.now
    }

    private var now: TimeInterval {
        let elapsed = clock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// The inputs as they are now; `complete` is false while the fold has not been heard from.
    func report(_ inputs: Inputs, complete: Bool) {
        guard inputs.area.width > 0, inputs.area.height > 0 else { return }
        settle.report(inputs, complete: complete, at: now)
        pump()
    }

    func resizeBegan() {
        settle.resizeBegan(at: now)
        pump()
    }

    func resizeEnded() {
        settle.resizeEnded(at: now)
        pump()
    }

    /// Nothing commits while the window's scene is in the background; what changed meanwhile commits on return.
    func setActive(_ active: Bool) {
        guard active != settle.isActive else { return }
        settle.setActive(active, at: now)
        pump()
    }

    /// The settle timing of a reader window. A test run can lengthen the quiet that turns a provisional commit final
    /// ("-uiTestProvisionalQuiet <seconds>"), so a change settles provisionally first and turns final later.
    static var defaultTiming: SettleTiming {
        #if DEBUG
        if UITestMode.isOn, let quiet = Double(CommandLine.value(after: "-uiTestProvisionalQuiet") ?? "") {
            return SettleTiming(provisionalQuiet: quiet)
        }
        #endif
        return .standard
    }

    /// The window's situation as the page index pins a width for it: the layout situation, the fold, the columns and
    /// the kind of window, so a Mac in full screen and in a free window, or a foldable flat and half open, keep their
    /// widths apart.
    func situation(columns: Int) -> String {
        "\(key.map { String(describing: $0) } ?? "none")|\(fold == nil ? "nofold" : "fold")|\(columns)|\(kind)"
    }

    /// Whether two columns fit this window at the current text size and the situation's margins.
    func twoColumnsFit(_ settings: AppSettings) -> Bool {
        guard let key, area.width > 0 else { return settings.twoColumnsFit }
        return ColumnPlan.fitsTwo(width: area.width, margins: settings.profile(for: key).margins, fontSize: settings.shownFontSize, fold: fold)
    }

    /// The margins and columns of this window's situation.
    func profile(_ settings: AppSettings) -> LayoutProfile {
        key.map { settings.profile(for: $0) } ?? settings.profile
    }

    /// The reading mode of this window's situation: another window in another situation keeps its own.
    func readerMode(_ settings: AppSettings) -> ReaderMode {
        settings.readerMode(for: profile(settings))
    }

    /// Chooses the reading mode for this window's situation.
    func choose(_ mode: ReaderMode, in settings: AppSettings) {
        if let key {
            settings.setReaderMode(mode, for: key)
        } else {
            settings.readerMode = mode
        }
    }

    /// Two columns are on screen in this window: chosen for its situation and fitting it.
    func showsTwoColumns(_ settings: AppSettings) -> Bool {
        profile(settings).columns == 2 && twoColumnsFit(settings)
    }

    private func pump() {
        let moment = now
        while let commit = settle.tick(at: moment) { apply(commit.value, final: commit.isFinal) }
        let pending = settle.isPending
        if isPending != pending { isPending = pending }
        timer?.cancel()
        guard let next = settle.nextCheck(after: moment) else { return }
        let wait = max(next - moment, 0)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.pump()
        }
    }

    private func apply(_ inputs: Inputs, final: Bool) {
        // Inside the window the live situation chains the near-square rule; the window's first one starts from the
        // situation the last window of its kind settled on, as the picture of its first page did.
        let previous = key ?? LayoutMemory.shared.previousSituation(kind: kind)
        let newKey = LayoutKey(device: inputs.posture == .none ? DeviceShape.idiom : .duo,
                               posture: inputs.posture == .open && inputs.halfOpen ? .half : inputs.posture,
                               area: inputs.shape.width > 0 && inputs.shape.height > 0 ? inputs.shape : inputs.area, previous: previous)
        // Only a situation settled for sure is remembered: a guess at the first-commit cap or a commit in the middle
        // of a resize without a signal never is.
        if final { LayoutMemory.shared.remember(newKey, kind: kind) }
        let wasFinal = isFinal
        isFinal = final
        let changed = key != newKey || area != inputs.area || fold != inputs.fold || generation == 0
        if key != newKey { key = newKey }
        if area != inputs.area { area = inputs.area }
        if fold != inputs.fold { fold = inputs.fold }
        // A provisional commit turning final changes nothing on screen; only the page index is told.
        if changed {
            generation += 1
        } else if final, !wasFinal {
            settledWithoutChange += 1
        }
    }
}

extension EnvironmentValues {
    /// The geometry of the reader window this view is in; nil outside a reader.
    @Entry var windowGeometry: WindowGeometry? = nil
}

/// Tells a window's geometry when the window is being resized by hand: AppKit's live resize on the Mac, the
/// scene's interactive resize on iPadOS. Without these the geometry settles by quiet alone.
struct ResizeWatcher {
    let geometry: WindowGeometry
}

#if os(macOS)
extension ResizeWatcher: NSViewRepresentable {
    func makeNSView(context: Context) -> Watcher {
        let view = Watcher()
        view.geometry = geometry
        return view
    }

    func updateNSView(_ view: Watcher, context: Context) {
        view.geometry = geometry
    }

    final class Watcher: NSView {
        weak var geometry: WindowGeometry?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            geometry?.kind = window.styleMask.contains(.fullScreen) ? .full : .free
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.geometry?.resizeBegan() }
            })
            observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.geometry?.resizeEnded() }
            })
            // A window entering or leaving full screen is one resize, committed when it lands.
            observers.append(center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.geometry?.resizeBegan() }
            })
            observers.append(center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.geometry?.kind = .full
                    self?.geometry?.resizeEnded()
                }
            })
            observers.append(center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.geometry?.resizeBegan() }
            })
            observers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.geometry?.kind = .free
                    self?.geometry?.resizeEnded()
                }
            })
        }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
#else
extension ResizeWatcher: UIViewRepresentable {
    func makeUIView(context: Context) -> Watcher {
        let view = Watcher()
        view.isUserInteractionEnabled = false
        view.geometry = geometry
        return view
    }

    func updateUIView(_ view: Watcher, context: Context) {
        view.geometry = geometry
    }

    final class Watcher: UIView {
        weak var geometry: WindowGeometry?
        private var observation: NSKeyValueObservation?
        private var resizing = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation = nil
            // Taken out of its window mid-drag: the drag is over for this view, so the geometry is not held.
            if window == nil { update(false) }
            guard let scene = window?.windowScene else { return }
            // The scene's geometry is observable: it changes with every step of a window drag, and says whether a
            // hand is resizing it.
            // The scene changes its geometry on the main thread, so the news is taken there at once.
            observation = scene.observe(\.effectiveGeometry, options: [.initial, .new]) { [weak self] scene, _ in
                MainActor.assumeIsolated {
                    // A scene as large as its screen is a full window; any other (Split View, a window on an iPad
                    // with windows) is free.
                    #if os(visionOS)
                    // A window in space has no screen to fill.
                    self?.geometry?.kind = .free
                    #else
                    let size = scene.effectiveGeometry.coordinateSpace.bounds.size
                    let screen = scene.screen.bounds.size
                    let full = abs(size.width - screen.width) < 1 && abs(size.height - screen.height) < 1
                        || abs(size.width - screen.height) < 1 && abs(size.height - screen.width) < 1
                    self?.geometry?.kind = full ? .full : .free
                    #endif
                    self?.update(scene.effectiveGeometry.isInteractivelyResizing)
                }
            }
        }

        private func update(_ now: Bool) {
            guard now != resizing else { return }
            resizing = now
            if now { geometry?.resizeBegan() } else { geometry?.resizeEnded() }
        }
    }
}
#endif
