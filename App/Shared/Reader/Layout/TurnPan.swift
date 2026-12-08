import ReaderLayout
import SwiftUI
#if os(iOS) || os(visionOS)
import UIKit
#endif

/// The touch sequence on the scrolling text, shared by the page-turn recogniser and the tap zones: a tap ends a
/// sequence only when the sequence allows it (it did not just stop the text coasting, it had a single finger).
@MainActor final class PanReferee {
    var sequence = PanSequence()
    /// Asked at touch-down: the text is coasting, animating or scrolling by itself.
    var columnMoving: () -> Bool = { false }
    /// Asked when a page would be taken in a direction; false lets the scroll view have the sequence.
    var canTurn: (Int) -> Bool = { _ in false }

    /// True when a tap that just ended may act on the tap zones.
    var allowsTap: Bool { sequence.allowsTap }
}

// visionOS has no system recogniser to wrap: the scroll view keeps every pull, and pages turn by their own gestures.
#if os(iOS)
/// The sideways pull that turns a page over the scrolling text. It decides once per touch sequence, at the
/// moment the system would start a pan, by the rules of `GestureArbiter`; the scroll view's own pan waits for
/// that decision, so a turn never starts on text that has already moved, and a scroll never turns into a turn.
struct TurnPanGesture: UIGestureRecognizerRepresentable {
    let referee: PanReferee
    /// False while the voice holds the text: no page is taken (a pull in progress is cancelled).
    var enabled = true
    /// What the reader should do, with the point the finger first touched (in the view's coordinates).
    let action: (PanSequence.Output, CGPoint) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(referee: referee) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        // Two fingers on a trackpad and a mouse wheel come through the same sequence as a finger: a sideways
        // swipe takes the page, anything else scrolls.
        recognizer.allowedScrollTypesMask = .all
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.referee = referee
        if recognizer.isEnabled != enabled { recognizer.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view)
        let velocity = recognizer.velocity(in: recognizer.view)
        let moved = CGSize(width: translation.x, height: translation.y)
        let speed = CGSize(width: velocity.x, height: velocity.y)
        let here = context.converter.localLocation
        let start = CGPoint(x: here.x - translation.x, y: here.y - translation.y)
        switch recognizer.state {
        case .began:
            // The decision was made when the recogniser asked to begin.
            if let direction = context.coordinator.taken {
                context.coordinator.taken = nil
                action(.beginTurn(direction: direction), start)
            }
            action(referee.sequence.handle(.move(translation: moved, velocity: speed, touches: recognizer.numberOfTouches)), start)
        case .changed:
            action(referee.sequence.handle(.move(translation: moved, velocity: speed, touches: recognizer.numberOfTouches)), start)
        case .ended:
            let width = recognizer.view?.bounds.width ?? 0
            action(referee.sequence.handle(.up(translation: moved, velocity: speed, width: width)), start)
        case .cancelled, .failed:
            action(referee.sequence.handle(.cancel), start)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var referee: PanReferee
        /// The direction of the page taken when the recogniser was allowed to begin.
        var taken: Int?

        init(referee: PanReferee) { self.referee = referee }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // The first finger of a sequence starts it clean.
            if recognizer.numberOfTouches == 0 { _ = referee.sequence.handle(.down(columnMoving: referee.columnMoving())) }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
            // A trackpad or wheel scroll has no touch: its first event starts the sequence the way a finger does.
            if event.type == .scroll, recognizer.state == .possible {
                _ = referee.sequence.handle(.down(columnMoving: referee.columnMoving()))
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let translation = pan.translation(in: pan.view), velocity = pan.velocity(in: pan.view)
            let output = referee.sequence.handle(.move(translation: CGSize(width: translation.x, height: translation.y),
                                                       velocity: CGSize(width: velocity.x, height: velocity.y),
                                                       touches: pan.numberOfTouches, now: true))
            guard case .beginTurn(let direction) = output else { return false }
            guard referee.canTurn(direction) else {
                referee.sequence.refuse()
                return false
            }
            taken = direction
            return true
        }

        /// The scroll view's pan waits until this one has decided: it scrolls only when no page is taken.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            isScrollPan(other)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !isScrollPan(other)
        }

        private func isScrollPan(_ other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }
}

/// Two fingers on a trackpad and a mouse wheel over a view that does not scroll (pages), as scroll deltas for
/// `PointerScroll`: the same translation the Mac's wheel catcher gives. Touches are left to the other gestures.
struct PointerScrollGesture: UIGestureRecognizerRepresentable {
    /// A delta in points with the content following the fingers, and its phase.
    let action: (CGSize, PointerScroll.Phase) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.allowedScrollTypesMask = .all
        recognizer.allowedTouchTypes = []
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view)
        let total = CGSize(width: translation.x, height: translation.y)
        let last = context.coordinator.last
        let delta = CGSize(width: total.width - last.width, height: total.height - last.height)
        context.coordinator.last = total
        switch recognizer.state {
        case .began: action(delta, .began)
        case .changed: action(delta, .changed)
        case .ended, .cancelled, .failed:
            action(delta, .ended)
            context.coordinator.last = .zero
        default: break
        }
    }

    final class Coordinator {
        var last: CGSize = .zero
    }
}
#endif
