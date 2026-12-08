import CoreGraphics
import ReaderCore

// The reader's input model. Every device the reader can be moved with — a finger, a trackpad, a mouse wheel, a
// click, a key or a menu item — is translated by the platform code into the events of this file, and the rules
// here decide what the text does. No platform keeps rules of its own, so a page turns, a scroll comes to rest and
// a tap zone acts the same way on an iPhone, an iPad with a trackpad, a Mac with a mouse and a Mac with a touch
// screen.

/// The kind of device a move came from. It never changes what a move does; it is kept for tests and diagnostics.
public enum InputKind: String, CaseIterable, Sendable {
    case touch, trackpad, wheel, click, keys
}

/// One step through the text, the same for a key, a menu item, a tap zone and an accessibility action.
public enum ReaderStep: String, CaseIterable, Codable, Sendable {
    case nextPage, previousPage, lineDown, lineUp, chapterStart, chapterEnd

    /// 1 toward the end of the book, -1 toward its start.
    public var direction: Int {
        switch self {
        case .nextPage, .lineDown, .chapterEnd: 1
        case .previousPage, .lineUp, .chapterStart: -1
        }
    }
}

/// What the reader should do for a step.
public enum ReaderMove: Equatable, Sendable {
    case none
    /// Pages: turn the sheet in this direction (a curl or a slide, as the reader shows pages).
    case turn(direction: Int)
    /// The column that also turns: the sheet lifts off the column, which lands at `to` under it.
    case turnColumn(direction: Int, to: CGFloat)
    /// The column scrolls to `to` (the height at the top of the text), which is a whole line's top.
    case scroll(to: CGFloat)
    /// The edge of what is laid out: the neighbouring chapter in this direction has to be joined or opened first.
    case edge(direction: Int)
    /// Pages: the first or the last page of the chapter.
    case chapterPage(last: Bool)
}

/// The scrolling column as the input rules see it. All heights are in column coordinates at the top of the text.
public struct ColumnState: Sendable, Equatable {
    /// The height at the top of the text now.
    public var y: CGFloat
    /// Height of the text area between the bands of paper above and below.
    public var viewport: CGFloat
    public var grid: LineGrid
    public var minY: CGFloat
    /// The height at the top of the text when the column is scrolled to its end.
    public var maxY: CGFloat
    /// Where the chapter on screen starts and ends in the column (a column can hold several chapters).
    public var chapterTop: CGFloat
    public var chapterBottom: CGFloat

    public init(y: CGFloat, viewport: CGFloat, grid: LineGrid, minY: CGFloat = 0, maxY: CGFloat, chapterTop: CGFloat? = nil,
                chapterBottom: CGFloat? = nil) {
        self.y = y
        self.viewport = viewport
        self.grid = grid
        self.minY = minY
        self.maxY = maxY
        self.chapterTop = chapterTop ?? minY
        self.chapterBottom = chapterBottom ?? (maxY + viewport)
    }

    /// Where a page turn in a direction lands: whole lines at the top, one line of the screen before kept in
    /// sight. Nil at the edge of the column, or when the turn would move the text by less than a few points.
    public func pageTarget(_ direction: Int) -> CGFloat? {
        let to = direction > 0 ? TurnStep.forward(from: y, viewport: viewport, grid: grid, maxY: maxY)
                               : TurnStep.backward(from: y, viewport: viewport, grid: grid, minY: minY)
        guard let to, abs(to - y) >= ReaderMotion.smallestMove else { return nil }
        return to
    }
}

/// The rules that turn a step into a move.
public enum ReaderMotion {
    /// A move shorter than this, in points, is no move: the text is already there.
    public static let smallestMove: CGFloat = 4

    /// A step on pages that turn. ↑ and ↓ turn the page too: pages have no lines to scroll by.
    public static func pages(_ step: ReaderStep) -> ReaderMove {
        switch step {
        case .nextPage, .lineDown: .turn(direction: 1)
        case .previousPage, .lineUp: .turn(direction: -1)
        case .chapterStart: .chapterPage(last: false)
        case .chapterEnd: .chapterPage(last: true)
        }
    }

    /// A step on the scrolling column. `turns` is true in the mode where the page also turns over the column:
    /// a page step there lifts the sheet; in the scroll-only mode the column scrolls a screen instead. Either
    /// way it lands on the same whole line.
    public static func column(_ step: ReaderStep, in column: ColumnState, turns: Bool) -> ReaderMove {
        switch step {
        case .nextPage, .previousPage:
            let direction = step.direction
            guard let to = column.pageTarget(direction) else { return .edge(direction: direction) }
            return turns ? .turnColumn(direction: direction, to: to) : .scroll(to: to)
        case .lineDown:
            guard let to = LineStep.down(from: column.y, grid: column.grid, maxY: column.maxY) else { return .edge(direction: 1) }
            return .scroll(to: to)
        case .lineUp:
            guard let to = LineStep.up(from: column.y, grid: column.grid, minY: column.minY) else { return .edge(direction: -1) }
            return .scroll(to: to)
        case .chapterStart:
            let to = max(column.chapterTop, column.minY)
            return abs(to - column.y) < 0.5 ? .none : .scroll(to: to)
        case .chapterEnd:
            let to = LineStep.chapterEnd(column)
            return abs(to - column.y) < 0.5 ? .none : .scroll(to: to)
        }
    }
}

/// Steps of one line through the scrolling column, always to a line's top so the line at the top is whole.
public enum LineStep {
    /// The next line's top below the one at the top of the text; nil at the end of the column.
    public static func down(from y: CGFloat, grid: LineGrid, maxY: CGFloat) -> CGFloat? {
        guard y < maxY - 0.5 else { return nil }
        let next = grid.firstIndex(atOrBelow: y + 0.5)
        guard next < grid.lines.count else { return maxY }
        return min(grid.lines[next].top, maxY)
    }

    /// The top of the line above the one at the top of the text (or of the cut line there); nil at the top.
    public static func up(from y: CGFloat, grid: LineGrid, minY: CGFloat = 0) -> CGFloat? {
        guard y > minY + 0.5 else { return nil }
        let index = grid.firstIndex(atOrBelow: y - 0.5)
        guard index > 0 else { return minY }
        return max(grid.lines[index - 1].top, minY)
    }

    /// The height from which the chapter's last line is the last whole line on screen.
    public static func chapterEnd(_ column: ColumnState) -> CGFloat {
        let grid = column.grid
        let after = grid.firstIndex(atOrBelow: column.chapterBottom - 0.5)
        guard after > 0 else { return min(max(column.chapterTop, column.minY), column.maxY) }
        let foot = grid.lines[after - 1].foot
        let first = grid.firstIndex(atOrBelow: foot - column.viewport - 0.5)
        let top = first < grid.lines.count ? grid.lines[first].top : foot - column.viewport
        return min(max(top, column.chapterTop, column.minY), column.maxY)
    }
}

/// How a scroll of the column ended, from whatever device moved it.
public enum ScrollEnd: Equatable, Sendable {
    /// A finger or two fingers on a trackpad let go: the scroll would coast on to `predicted` at `velocity`
    /// points per second (positive toward the end of the column).
    case release(predicted: CGFloat, velocity: CGFloat)
    /// The column stopped by itself at `y`: a mouse wheel's notches, auto-scroll stopped, a bounce at an end.
    case stopped(at: CGFloat)
}

public enum ScrollRest {
    /// Where the column comes to rest so the first line at the top of the text is whole.
    public static func rest(_ end: ScrollEnd, in column: ColumnState) -> CGFloat {
        switch end {
        case let .release(predicted, velocity):
            LineSnap.rest(predicted: predicted, velocity: velocity, grid: column.grid, minY: column.minY, maxY: column.maxY,
                          viewport: column.viewport)
        case .stopped(let y):
            LineSnap.settle(at: y, grid: column.grid, minY: column.minY, maxY: column.maxY, viewport: column.viewport)
        }
    }
}

/// The nine tap zones of the page: three columns and three rows, read left to right, top to bottom. A click is
/// a tap: the zone is found the same way for both.
public enum TapGrid {
    /// The zone a point falls in, 0...8, for a page of `size`.
    public static func zone(of point: CGPoint, in size: CGSize) -> Int {
        let width = size.width.isFinite ? max(size.width, 1) : 1
        let height = size.height.isFinite ? max(size.height, 1) : 1
        let column = min(Int((point.x / width).unitClamped * 3), 2)
        let row = min(Int((point.y / height).unitClamped * 3), 2)
        return row * 3 + column
    }

    /// The zone in the middle, which always shows the controls when no other zone does.
    public static let centre = 4
}

/// Two-finger scrolls on a trackpad and the notches of a mouse wheel, translated into the touch sequence of
/// `PanSequence`: the same arbiter tells a page turn from a scroll, and the same release rule decides whether a
/// turned page goes over. A trackpad swipe sideways takes the page like a finger does; a notch of a sideways wheel
/// turns it at once.
public struct PointerScroll: Sendable {
    public enum Phase: Sendable, Equatable {
        /// The fingers touched the trackpad and started to move.
        case began
        case changed
        /// The fingers lifted.
        case ended
        /// The system coasts on after the fingers lifted.
        case momentum
        /// One notch of a mouse wheel, which has no phases: a whole gesture of its own. Its delta is in points
        /// (`notchPoints` for one notch).
        case notch
    }

    public struct Result: Equatable, Sendable {
        /// What the touch sequence asks of the reader, in order.
        public var outputs: [PanSequence.Output] = []
        /// A view that does not scroll (pages) turns once per gesture when a scroll has gone this far.
        public var flip: Int?
        /// The delta belongs to the reader (a page is being turned): the scroll view must not get it.
        public var consumed = false
    }

    /// Travel along the text, in points, after which a scroll over pages that do not scroll turns the page.
    public static let flipTravel: CGFloat = 40
    /// How many points the platform counts one notch of a mouse wheel as.
    public static let notchPoints: CGFloat = 41

    public private(set) var sequence = PanSequence()
    public private(set) var travel: CGSize = .zero
    public private(set) var velocity: CGSize = .zero
    private var lastTime: Double?
    private var flipped = false
    /// True over pages, which do not scroll: a scroll along the text turns the page instead.
    public var scrollFlips: Bool

    public init(scrollFlips: Bool = false) {
        self.scrollFlips = scrollFlips
    }

    /// Feeds one scroll event: its delta in points with the content following the fingers, its phase and its
    /// time in seconds. `width` is the width of the sheet a turn would take.
    public mutating func handle(delta: CGSize, phase: Phase, time: Double, width: CGFloat, columnMoving: Bool = false) -> Result {
        var result = Result()
        switch phase {
        case .began:
            begin(columnMoving: columnMoving)
            add(delta, time: time)
            move(into: &result)
        case .changed:
            if !sequence.active {
                begin(columnMoving: columnMoving)
            }
            add(delta, time: time)
            move(into: &result)
        case .ended:
            guard sequence.active else { return result }
            add(delta, time: time)
            let turning = sequence.turning
            let output = sequence.handle(.up(translation: travel, velocity: velocity, width: width))
            if output != .tap, output != .nothing { result.outputs.append(output) }
            result.consumed = turning
        case .momentum:
            // The coasting after a swipe that took the page is the page's; after a scroll it is the scroll view's.
            if case .turn = sequence.intent { result.consumed = true }
        case .notch:
            begin(columnMoving: columnMoving)
            travel = delta
            velocity = .zero
            let first = sequence.handle(.move(translation: travel, velocity: .zero, touches: 1, now: true))
            if first != .nothing { result.outputs.append(first) }
            let turning = sequence.turning
            if !turning { flipIfFar(into: &result) }
            let last = sequence.handle(.up(translation: travel, velocity: .zero, width: width))
            if last != .tap, last != .nothing { result.outputs.append(last) }
            result.consumed = turning
        }
        return result
    }

    /// The reader could not take the page: the rest of the gesture is a scroll.
    public mutating func refuse() {
        sequence.refuse()
    }

    private mutating func begin(columnMoving: Bool) {
        _ = sequence.handle(.down(columnMoving: columnMoving))
        travel = .zero
        velocity = .zero
        lastTime = nil
        flipped = false
    }

    private mutating func add(_ delta: CGSize, time: Double) {
        travel.width += delta.width
        travel.height += delta.height
        if let lastTime, time > lastTime {
            let dt = time - lastTime
            let fresh = CGSize(width: delta.width / dt, height: delta.height / dt)
            // A light smoothing: trackpad events come unevenly.
            velocity = CGSize(width: velocity.width * 0.4 + fresh.width * 0.6, height: velocity.height * 0.4 + fresh.height * 0.6)
        }
        lastTime = time
    }

    private mutating func move(into result: inout Result) {
        let output = sequence.handle(.move(translation: travel, velocity: velocity, touches: 1))
        if output != .nothing { result.outputs.append(output) }
        if !sequence.turning { flipIfFar(into: &result) }
        result.consumed = sequence.turning
    }

    private mutating func flipIfFar(into result: inout Result) {
        guard scrollFlips, !flipped, sequence.intent == .scroll else { return }
        // Fingers moving up bring the later text up: the next page.
        if abs(travel.height) > Self.flipTravel {
            flipped = true
            result.flip = travel.height < 0 ? 1 : -1
        }
    }
}
