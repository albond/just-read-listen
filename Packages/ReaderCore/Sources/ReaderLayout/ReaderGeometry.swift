import CoreGraphics
import Foundation

/// The width of a column's text floored to a step: a window resized by a few points keeps the
/// width its text was set for, so the lines are not broken again; what the step takes off goes to the side
/// margins, half on each side. A step of 1 floors to the whole point, as the reader always did.
public enum WidthSnap {
    /// The step when the setting is on.
    public static let standardStep: CGFloat = 4

    /// `width` floored to `step`; never below 40 points or the width itself, whichever is less.
    public static func floor(_ width: CGFloat, step: CGFloat) -> CGFloat {
        guard step > 1, width > 0 else { return width }
        return max((width / step).rounded(.down) * step, min(width, 40))
    }
}

/// The one layout of the reader's text area. The picture of the open page the shelf
/// draws when a book opens, the picture it draws when the book closes, the pages and the scrolling column all
/// take their text area from here, so the four can never cut the text differently.
public enum ReaderGeometry {
    /// Everything the text area depends on.
    public struct Inputs: Hashable, Sendable {
        /// The size of the view the text is drawn in: the whole window for a picture of the screen, the text
        /// view's own size in the reader.
        public var size: CGSize
        /// The strip kept clear at the top: the status bar and sensor housing on iOS (never the navigation bar,
        /// which floats over the text), the toolbar of a Mac window for a picture drawn over the whole window.
        public var topInset: CGFloat
        /// The strip kept clear at the foot, below the status line: the home indicator for a picture of the
        /// whole window; zero in the reader, whose view ends above it.
        public var bottomInset: CGFloat
        /// The status line under the text, or the page numbers under the columns of a spread; zero where the
        /// view already ends above it.
        public var statusLine: CGFloat
        /// The border the reader chose for the window's situation.
        public var margins: TextMargins
        /// The columns wanted: 1, or 2 for a spread where two fit.
        public var columns: Int
        /// Take `columns` as they are, whether two fit or not: pages already cut as a spread are drawn so until
        /// they are cut again.
        public var exact: Bool
        public var fontSize: Double
        /// The longest line of one column, in points; nil without a limit.
        public var maxTextWidth: CGFloat?
        /// The fold of an open foldable across the text area.
        public var fold: Fold?
        /// The step a column's width is floored to (`WidthSnap`); 1 for the whole point.
        public var widthStep: CGFloat

        public init(size: CGSize, topInset: CGFloat = 0, bottomInset: CGFloat = 0, statusLine: CGFloat = 0,
                    margins: TextMargins, columns: Int, exact: Bool = false, fontSize: Double,
                    maxTextWidth: CGFloat? = nil, fold: Fold? = nil, widthStep: CGFloat = 1) {
            self.size = size
            self.topInset = topInset
            self.bottomInset = bottomInset
            self.statusLine = statusLine
            self.margins = margins
            self.columns = columns
            self.exact = exact
            self.fontSize = fontSize
            self.maxTextWidth = maxTextWidth
            self.fold = fold
            self.widthStep = widthStep
        }
    }

    /// Where the text goes: the area under the top strip and above the status line, and its columns.
    public struct Plan: Hashable, Sendable {
        /// The text area: the view less the strips at the top and the foot.
        public var area: CGSize
        public var columns: ColumnPlan
        /// The text is cut as a spread.
        public var spread: Bool { columns.columns == 2 }
        /// The size each column's text is cut for.
        public var textSize: CGSize { columns.textSize }
    }

    /// The plan for `inputs`.
    public static func plan(_ inputs: Inputs) -> Plan {
        let area = CGSize(width: max(inputs.size.width, 0),
                          height: max(inputs.size.height - inputs.topInset - inputs.bottomInset - inputs.statusLine, 0))
        let two: Bool
        if inputs.exact {
            two = inputs.columns == 2
        } else {
            two = inputs.columns == 2 && ColumnPlan.fitsTwo(width: area.width, margins: inputs.margins, fontSize: inputs.fontSize,
                                                            fold: inputs.fold)
        }
        // One column keeps its lines to the situation's length; two columns keep the chosen border.
        let margins = two ? inputs.margins : inputs.margins.capping(width: area.width, maxTextWidth: inputs.maxTextWidth)
        return Plan(area: area, columns: ColumnPlan(area: area, margins: margins, exactly: two ? 2 : 1, fold: inputs.fold,
                                                     widthStep: inputs.widthStep))
    }
}

/// Whether a window fills its screen: a Mac window in full screen or an iOS scene with the screen's bounds
/// ("full"), or any other window ("free"). Situations and widths are remembered apart for the two.
public enum WindowKind: String, Codable, Hashable, Sendable {
    case full, free
}

/// The last settled situation of a reader window, one per kind of device and kind of window. A new window starts from
/// it: a window near square takes the orientation the last window of its kind settled on, as a window resized through
/// square keeps its own. Kept on this device only; it is no user data and never synced.
public struct SituationMemory: Codable, Equatable, Sendable {
    private var keys: [String: LayoutKey] = [:]

    public init() {}

    private static func name(_ device: DeviceClass, _ kind: WindowKind) -> String { "\(device.rawValue).\(kind.rawValue)" }

    /// The situation the last window of this kind on this device settled on.
    public func previous(device: DeviceClass, kind: WindowKind) -> LayoutKey? {
        keys[Self.name(device, kind)]
    }

    /// A window of this kind settled, for sure, on `key`. Only final commits are remembered.
    public mutating func remember(_ key: LayoutKey, device: DeviceClass, kind: WindowKind) {
        keys[Self.name(device, kind)] = key
    }
}

/// The strip kept clear at the top of a window for its status bar, remembered
/// per window shape: the largest seen for the shape, so hiding the status bar with the controls never moves the
/// text, and a window opening in a shape seen before is cut with the right top from its first frame. A shape not
/// seen yet takes the last value of the same kind of device held the same way. At most `capacity` shapes are
/// kept, the least recently seen going first. iOS only; a Mac window has no such strip.
public struct TopInsetMemory: Codable, Equatable, Sendable {
    /// A window's shape: its size and its side insets, in whole points. A foldable moving to its other screen
    /// reports a passing inset for the old layout; the sides keep it from sticking to the new one.
    public struct Shape: Hashable, Codable, Sendable {
        public var width: Int
        public var height: Int
        public var left: Int
        public var right: Int

        public init(width: CGFloat, height: CGFloat, left: CGFloat = 0, right: CGFloat = 0) {
            self.width = Int(width.rounded())
            self.height = Int(height.rounded())
            self.left = Int(left.rounded())
            self.right = Int(right.rounded())
        }

        var orientation: ScreenOrientation { width > height ? .landscape : .portrait }
    }

    private struct Entry: Codable, Equatable, Sendable {
        var shape: Shape
        var inset: Double
    }

    public static let capacity = 64

    /// The shapes, the most recently seen last.
    private var entries: [Entry] = []
    /// The last inset per kind of device and orientation, for shapes not seen yet.
    private var lastByKind: [String: Double] = [:]

    public init() {}

    public var count: Int { entries.count }

    private static func kind(_ device: DeviceClass, _ shape: Shape) -> String { "\(device.rawValue).\(shape.orientation.rawValue)" }

    /// The window reports its safe top: the inset the text keeps from now on, the largest for the shape.
    @discardableResult
    public mutating func note(safeTop: CGFloat, shape: Shape, device: DeviceClass) -> CGFloat {
        let known = entries.firstIndex { $0.shape == shape }
        let was = known.map { entries[$0].inset } ?? 0
        let inset = max(Double(safeTop), was)
        if let known { entries.remove(at: known) }
        entries.append(Entry(shape: shape, inset: inset))
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        lastByKind[Self.kind(device, shape)] = inset
        return CGFloat(inset)
    }

    /// The inset a window of `shape` keeps, never less than its own safe top: as remembered for the shape, or else
    /// the last of the same device held the same way.
    public func inset(for shape: Shape, device: DeviceClass, safeTop: CGFloat = 0) -> CGFloat {
        let remembered = entries.last { $0.shape == shape }?.inset ?? lastByKind[Self.kind(device, shape)] ?? 0
        return max(safeTop, CGFloat(remembered))
    }
}

/// Where the screen of a scrolling column starts for a place past the chapter's text: on the
/// chapter's last screen, the first whole line at or below the chapter's height less the screen's. It is never
/// pulled back above that, so the end of the chapter stays in sight; a chapter shorter than a screen starts at
/// its top.
public enum ColumnStart {
    /// The top of the chapter's last screen, in 1/32 pt from the chapter's top. `heightQ` is the chapter's height,
    /// `tops` its line tops in ascending order, both in 1/32 pt; `textHeight` the height of the text on screen.
    public static func pastText(heightQ: Int, tops: [Int], textHeight: CGFloat) -> Int {
        let screen = Int((max(textHeight, 0) * 32).rounded(.down))
        let wanted = max(0, heightQ - screen)
        guard wanted > 0 else { return 0 }
        // The first line at or below: a line cut by the top of the screen would pull the start back.
        var low = 0, high = tops.count
        while low < high {
            let middle = (low + high) / 2
            if tops[middle] < wanted { low = middle + 1 } else { high = middle }
        }
        return low < tops.count ? tops[low] : wanted
    }

    /// The same in points.
    public static func pastText(height: CGFloat, tops: [CGFloat], textHeight: CGFloat) -> CGFloat {
        func q(_ value: CGFloat) -> Int { Int((value * 32).rounded()) }
        return CGFloat(pastText(heightQ: q(height), tops: tops.map(q), textHeight: textHeight)) / 32
    }
}

/// Holds the voice's page following while the text is being cut or a page is turning: the newest follow that came
/// meanwhile is applied once, after the cut or turn, never on pages about to be replaced and never lost.
public struct FollowQueue<Value: Sendable>: Sendable {
    /// The newest follow that came while busy.
    public private(set) var queued: Value?
    public private(set) var isBusy = false

    public init() {}

    /// The voice moved on: the follow to apply now, or nil while a cut or a turn holds it.
    public mutating func offer(_ value: Value) -> Value? {
        guard isBusy else {
            queued = nil
            return value
        }
        queued = value
        return nil
    }

    /// A cut or a turn started or ended. When it ends, the follow held meanwhile (if any) is the one to apply.
    public mutating func setBusy(_ busy: Bool) -> Value? {
        isBusy = busy
        guard !busy, let value = queued else { return nil }
        queued = nil
        return value
    }
}

/// Runs one piece of work per key at a time: a second call while the
/// first runs waits for it and takes its result, rather than doing the work again beside it.
@MainActor
public final class SingleFlight<Key: Hashable & Sendable, Value: Sendable> {
    private var running: [Key: Task<Value, Never>] = [:]

    public init() {}

    /// Whether work for `key` is under way.
    public func isRunning(_ key: Key) -> Bool { running[key] != nil }

    /// Runs `work` for `key`, or joins the run already under way.
    public func run(_ key: Key, _ work: @escaping @MainActor () async -> Value) async -> Value {
        if let flight = running[key] { return await flight.value }
        let flight = Task { @MainActor in await work() }
        running[key] = flight
        let value = await flight.value
        running[key] = nil
        return value
    }
}

/// Pages the shelf cut for the picture of the open page, handed to the reader: the reader
/// shows them as its first layout when its own plan is the same, so a book opens on a single cut. Taken once;
/// a plan that differs drops them, and the reader cuts its own.
public struct OpeningHandover<Key: Equatable & Sendable, Value: Sendable>: Sendable {
    private struct Held: Sendable {
        var key: Key
        var value: Value
    }

    private var held: Held?

    public init() {}

    public var isEmpty: Bool { held == nil }

    public mutating func hand(_ value: Value, for key: Key) {
        held = Held(key: key, value: value)
    }

    /// What was handed over for exactly `key`; nil otherwise. Whatever was held is gone after this.
    public mutating func take(for key: Key) -> Value? {
        defer { held = nil }
        guard let held, held.key == key else { return nil }
        return held.value
    }
}

/// How a jump to a place is shown: within the chapter on screen the pages or the column
/// already laid out are kept and the screen only moves; another chapter, or a book of fixed pages, loads anew.
public enum JumpRoute: Equatable, Sendable {
    case inPlace
    case reload

    public static func route(target: Int, current: Int, laidOut: Bool, pageBook: Bool) -> JumpRoute {
        target == current && laidOut && !pageBook ? .inPlace : .reload
    }
}
