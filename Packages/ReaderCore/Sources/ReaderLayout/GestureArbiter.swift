import CoreGraphics

/// What one touch sequence on the scrolling text is for. It is decided once, when the finger has moved far
/// enough to tell, and never changes until every finger is up: a drag that started scrolling stays a scroll, a
/// sideways pull that took the page stays a turn.
public enum PanIntent: Equatable, Sendable {
    /// The finger has not moved far enough yet.
    case undecided
    /// A page turn: 1 forward (pulled to the left), -1 back.
    case turn(direction: Int)
    /// The column scrolls; no page turn can start in this sequence.
    case scroll
    /// Neither: more than one finger.
    case none
}

/// The rules that tell a page turn from a scroll in the mode that does both, and that the page view uses too.
public enum GestureArbiter {
    /// Travel, in points, before the intent is decided.
    public static let slop: CGFloat = 10
    /// A turn is within 30° of horizontal: `|x| ≥ tan(60°)·|y|`.
    public static let axisRatio: CGFloat = 1.73
    /// Below this speed, in points per second, the velocity says nothing about the direction.
    public static let calmSpeed: CGFloat = 100

    /// The intent of a move. Below `slop` it stays undecided unless `now` is set: the system recogniser asks
    /// once and must get an answer, which then goes by the angle alone.
    public static func intent(translation: CGSize, velocity: CGSize, touches: Int, now: Bool = false) -> PanIntent {
        if touches > 1 { return .none }
        let across = abs(translation.width), along = abs(translation.height)
        let travel = (across * across + along * along).squareRoot()
        if travel < slop, !now { return .undecided }
        if travel < 0.01 { return .scroll }
        let speedAcross = abs(velocity.width), speedAlong = abs(velocity.height)
        let speed = (speedAcross * speedAcross + speedAlong * speedAlong).squareRoot()
        let sideways = across >= axisRatio * along && (speedAcross >= speedAlong || speed < calmSpeed)
        guard sideways else { return .scroll }
        return .turn(direction: translation.width < 0 ? 1 : -1)
    }

    /// Where a release carries on to, as a scroll view coasting at its normal rate would take it.
    public static func projected(_ translation: CGFloat, velocity: CGFloat) -> CGFloat {
        // UIKit's normal deceleration keeps 0.998 of the speed per millisecond: it coasts v · 0.998 / 0.002 / 1000.
        translation + velocity * 0.499
    }

    /// Once moved, a sheet goes over, unless the finger is moving back when it lets go: then it drops back.
    /// `travel` and `predicted` are horizontal screen translations; `direction` is the turn's direction.
    public static func turnCompletes(direction: Int, travel: CGFloat, predicted: CGFloat, width: CGFloat) -> Bool {
        let along = -travel * CGFloat(direction), ahead = -predicted * CGFloat(direction)
        return along > 4 && ahead - along > -width * 0.06
    }
}

/// One touch sequence on the scrolling text from the first finger down to the last one up, fed with what the
/// fingers do; it answers what the reader should do. The state is per sequence: a new touch-down starts clean, and
/// a cancelled sequence (a system gesture, a sheet, the app leaving) always ends what it started.
public struct PanSequence: Sendable, Equatable {
    public enum Event: Sendable, Equatable {
        /// The first finger touched. `columnMoving`: the text was coasting, animating or scrolling by itself.
        case down(columnMoving: Bool)
        /// The fingers moved. `now`: the system asks for the decision at this very move.
        case move(translation: CGSize, velocity: CGSize, touches: Int, now: Bool = false)
        /// The last finger lifted. `width` is the width of the sheet.
        case up(translation: CGSize, velocity: CGSize, width: CGFloat)
        /// The system took the touches away.
        case cancel
    }

    public enum Output: Sendable, Equatable {
        case nothing
        /// Take the page in this direction. The reader may refuse (`refuse()`), at the edge of the text.
        case beginTurn(direction: Int)
        /// Move the taken page with the finger.
        case dragTurn(translation: CGSize)
        /// Let the page go: over to the next one, or back.
        case endTurn(complete: Bool, acrossSpeed: CGFloat)
        /// Put the page back where it was: the sequence was cancelled.
        case cancelTurn
        /// A tap: the tap zones may act.
        case tap
    }

    public private(set) var intent: PanIntent = .undecided
    /// The touch only stopped the moving text: its tap does nothing else.
    public private(set) var stoppedColumn = false
    /// A page is held right now.
    public private(set) var turning = false
    /// More than one finger touched in this sequence.
    public private(set) var multiTouch = false
    public private(set) var active = false

    public init() {}

    /// True when a tap at the end of this sequence may act on the tap zones.
    public var allowsTap: Bool { !stoppedColumn && !multiTouch && intent == .undecided && !turning }

    public mutating func handle(_ event: Event) -> Output {
        switch event {
        case .down(let moving):
            self = PanSequence()
            active = true
            stoppedColumn = moving
            return .nothing
        case let .move(translation, velocity, touches, now):
            if touches > 1 { multiTouch = true }
            if intent == .undecided {
                intent = GestureArbiter.intent(translation: translation, velocity: velocity, touches: multiTouch ? 2 : touches, now: now)
                if case .turn(let direction) = intent {
                    turning = true
                    return .beginTurn(direction: direction)
                }
                return .nothing
            }
            return turning ? .dragTurn(translation: translation) : .nothing
        case let .up(translation, velocity, width):
            defer { active = false }
            if turning, case .turn(let direction) = intent {
                turning = false
                let predicted = GestureArbiter.projected(translation.width, velocity: velocity.width)
                return .endTurn(complete: GestureArbiter.turnCompletes(direction: direction, travel: translation.width,
                                                                       predicted: predicted, width: width),
                                acrossSpeed: -velocity.width * CGFloat(direction))
            }
            if intent == .undecided, !stoppedColumn, !multiTouch { return .tap }
            return .nothing
        case .cancel:
            defer {
                active = false
                // A tap cannot end a cancelled sequence.
                stoppedColumn = true
            }
            if turning {
                turning = false
                return .cancelTurn
            }
            return .nothing
        }
    }

    /// The reader could not take the page (the edge of what is loaded, a turn already settling): the sequence
    /// is a scroll from here on.
    public mutating func refuse() {
        turning = false
        intent = .scroll
    }

    /// Whether the text counts as moving when a finger lands (`Event.down(columnMoving:)`), so the touch only stops
    /// it. Only a move the reader set going is stopped so: the text coasting after a flick, and auto-scroll. The
    /// app's own short moves (a line settling at the top, a screen turned by a tap zone) are not: a tap during one
    /// used to be swallowed, so a quick second tap on an edge or a tap in the middle right after did nothing.
    public static func columnMoving(coasting: Bool, appAnimating: Bool, autoScrolling: Bool) -> Bool {
        coasting || autoScrolling
    }
}
