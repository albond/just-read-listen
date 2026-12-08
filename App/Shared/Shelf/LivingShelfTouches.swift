import SwiftUI

#if os(iOS) || os(visionOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Tells of every touch that begins anywhere in the shelf's window, sheets included, without taking it from
/// whatever it was meant for.
struct LivingShelfTouches: UIViewRepresentable {
    let touched: () -> Void

    func makeUIView(context: Context) -> WatcherView { WatcherView() }

    func updateUIView(_ view: WatcherView, context: Context) { view.touched = touched }

    static func dismantleUIView(_ view: WatcherView, coordinator: ()) { view.detach() }

    final class WatcherView: UIView {
        var touched: () -> Void = {}
        private var recognizer: TouchRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            let recognizer = TouchRecognizer(target: nil, action: nil)
            recognizer.began = { [weak self] in self?.touched() }
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
        }
    }

    /// Fails at once on every touch, after telling of it: no touch is delayed, cancelled or kept from others.
    final class TouchRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var began: () -> Void = {}

        override init(target: Any?, action: Selector?) {
            super.init(target: target, action: action)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            began()
            state = .failed
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

#elseif os(macOS)
import AppKit

/// Tells of every click and key press in the app, without taking it from whatever it was meant for.
struct LivingShelfTouches: NSViewRepresentable {
    let touched: () -> Void

    func makeNSView(context: Context) -> WatcherView { WatcherView() }

    func updateNSView(_ view: WatcherView, context: Context) { view.touched = touched }

    static func dismantleNSView(_ view: WatcherView, coordinator: ()) { view.detach() }

    final class WatcherView: NSView {
        var touched: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
                self?.touched()
                return event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
#else
/// Apple TV has no touches on the screen: the remote moves the focus, which the shelf follows on its own.
struct LivingShelfTouches: View {
    let touched: () -> Void

    var body: some View { EmptyView() }
}
#endif
