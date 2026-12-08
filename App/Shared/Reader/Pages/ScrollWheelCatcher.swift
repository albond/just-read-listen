#if os(macOS)
import AppKit
import ReaderLayout
import SwiftUI

/// Hands the scroll wheel and the trackpad's two-finger moves over the view to `action`, which SwiftUI has no
/// gesture for outside a scroll view. The deltas are in points, with the content following the fingers. The
/// action returns whether it took the event; one it leaves goes on to the views under the pointer.
struct ScrollWheelCatcher: NSViewRepresentable {
    enum Phase {
        case began, changed, ended, momentum
        /// A notch of a mouse wheel, which has no phases: a whole gesture of its own, `notchPoints` long.
        case notch
    }

    let action: (CGSize, Phase) -> Bool

    init(action: @escaping (CGSize, Phase) -> Bool) {
        self.action = action
    }

    /// A catcher that takes every event over its view.
    init(always action: @escaping (CGSize, Phase) -> Void) {
        self.action = { delta, phase in
            action(delta, phase)
            return true
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.action = action
    }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) {
        view.stop()
    }

    final class CatcherView: NSView {
        var action: ((CGSize, Phase) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(point) else { return event }
                // A sheet or a popover over the page keeps its own scrolling.
                guard window.attachedSheet == nil else { return event }
                let phase: Phase
                if !event.momentumPhase.isEmpty {
                    phase = .momentum
                } else if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                    phase = .began
                } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                    phase = .ended
                } else if event.phase.isEmpty {
                    // A mouse wheel has no phases: every notch is a gesture of its own.
                    let notch = PointerScroll.notchPoints
                    let taken = self.action?(CGSize(width: event.scrollingDeltaX * notch, height: event.scrollingDeltaY * notch), .notch) ?? false
                    return taken ? nil : event
                } else {
                    phase = .changed
                }
                let taken = self.action?(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), phase) ?? false
                return taken ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        // Clicks and drags go to the SwiftUI page under it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
