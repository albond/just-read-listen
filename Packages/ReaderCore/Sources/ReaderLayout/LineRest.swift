import CoreGraphics

/// The tops of every line and picture of a scrolling column, in column coordinates (0 at the column's top), from
/// the top down. It is built with the layout, from the same entries the reader's place is found in, so a scroll
/// that rests on one of these tops shows that line whole at the top of the text.
public struct LineGrid: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        /// Where the line or picture starts.
        public let top: CGFloat
        /// The lowest point it draws: the line's descent, a picture's foot.
        public let foot: CGFloat

        public init(top: CGFloat, foot: CGFloat) {
            self.top = top
            self.foot = max(foot, top)
        }
    }

    /// Sorted by top; no two share a top.
    public let lines: [Line]

    public static let empty = LineGrid(lines: [])

    public init(lines: [Line]) {
        var sorted = lines.sorted { $0.top < $1.top }
        // Two entries at one height (a block starting inside a line) are one place to rest at.
        var unique: [Line] = []
        unique.reserveCapacity(sorted.count)
        for line in sorted {
            if let last = unique.last, abs(last.top - line.top) < 0.01 {
                unique[unique.count - 1] = Line(top: last.top, foot: max(last.foot, line.foot))
            } else {
                unique.append(line)
            }
        }
        sorted = unique
        self.lines = sorted
    }

    /// The grid of one chapter set as a column.
    public init(column: ChapterLines) {
        self.init(lines: column.entries.map { Line(top: $0.top, foot: $0.foot) })
    }

    /// Several grids one under another, each moved down to where its part starts in the joined column.
    public static func joined(_ parts: [(grid: LineGrid, top: CGFloat)]) -> LineGrid {
        var all: [Line] = []
        all.reserveCapacity(parts.reduce(0) { $0 + $1.grid.lines.count })
        for part in parts {
            for line in part.grid.lines { all.append(Line(top: line.top + part.top, foot: line.foot + part.top)) }
        }
        return LineGrid(lines: all)
    }

    public var isEmpty: Bool { lines.isEmpty }

    /// Index of the first line whose top is at or below `y`.
    public func firstIndex(atOrBelow y: CGFloat) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].top >= y { high = middle } else { low = middle + 1 }
        }
        return low
    }

    /// The tops just around a height: the last one at or above it and the first one below it.
    public func neighbours(of y: CGFloat) -> (above: CGFloat?, below: CGFloat?) {
        let index = firstIndex(atOrBelow: y)
        if index < lines.count, abs(lines[index].top - y) < 0.01 {
            return (lines[index].top, index + 1 < lines.count ? lines[index + 1].top : nil)
        }
        return (index > 0 ? lines[index - 1].top : nil, index < lines.count ? lines[index].top : nil)
    }

    /// True when the first line in sight at the top of the text, `y`, is cut: the text top falls inside a line
    /// rather than on its top.
    public func isCut(at y: CGFloat, tolerance: CGFloat = 0.5) -> Bool {
        let (above, below) = neighbours(of: y)
        guard let above else { return false }
        if y - above <= tolerance { return false }
        if let below, below - y <= tolerance { return false }
        return true
    }
}

/// Where a scroll comes to rest so that the first line at the top of the text is whole. All heights are in
/// column coordinates at the top of the text: the height of the column that stands just under the top band.
public enum LineSnap {
    /// Below this speed, in points per second, a release counts as a slow drag: it rests on the nearer line.
    public static let calmSpeed: CGFloat = 80

    /// The resting height for a scroll that would end at `predicted`, moving at `velocity` points per second
    /// (positive while the column moves up, toward its end).
    public static func rest(predicted y: CGFloat, velocity: CGFloat, grid: LineGrid, minY: CGFloat = 0, maxY: CGFloat,
                            viewport: CGFloat) -> CGFloat {
        guard !grid.isEmpty, maxY > minY else { return y }
        if y <= minY + 0.5 || y >= maxY - 0.5 { return y }
        let (aboveTop, belowTop) = grid.neighbours(of: y)
        guard let above = aboveTop else { return y }
        if abs(y - above) < 0.01 { return above }
        // Past the last line (the space under the chapter or the book): nothing to rest on.
        guard let below = belowTop else { return y }
        if below - above > max(viewport, 1) { return y }
        let chosen: CGFloat
        if abs(velocity) < calmSpeed {
            chosen = y - above <= below - y ? above : below
        } else {
            chosen = velocity > 0 ? below : above
        }
        // A rest past the end of the column cannot be reached: the scroll ends at the end.
        if chosen > maxY {
            // A flick runs on to the end; a slow release goes back to the line above only when it is nearer.
            if abs(velocity) >= calmSpeed { return y }
            return y - above <= maxY - y ? max(above, minY) : y
        }
        return max(chosen, minY)
    }

    /// The rest for a scroll that already stopped: the nearer whole line, never more than half a line away.
    public static func settle(at y: CGFloat, grid: LineGrid, minY: CGFloat = 0, maxY: CGFloat, viewport: CGFloat) -> CGFloat {
        rest(predicted: y, velocity: 0, grid: grid, minY: minY, maxY: maxY, viewport: viewport)
    }
}

/// Where a page turn or a tap on an edge takes the scrolling column: whole lines at the top, and one line of the
/// screen before kept in sight.
public enum TurnStep {
    /// Going forward from `y` (the height at the top of the text) with a text area `viewport` tall: the last line
    /// that is whole on screen comes to the top. Nil at the end of the column.
    public static func forward(from y: CGFloat, viewport: CGFloat, grid: LineGrid, maxY: CGFloat) -> CGFloat? {
        guard y < maxY - 0.5 else { return nil }
        let bottom = y + viewport
        // The lines below the one at the top; the last of them still whole on screen comes up.
        let next = grid.firstIndex(atOrBelow: y + 0.5)
        var chosen: CGFloat?
        var index = next
        while index < grid.lines.count, grid.lines[index].foot <= bottom + 0.5 {
            chosen = grid.lines[index].top
            index += 1
        }
        if chosen == nil {
            // The screen holds a single line, or a picture taller than it: on to the next line when it starts on
            // screen, a screenful on otherwise.
            if next < grid.lines.count, grid.lines[next].top <= bottom { chosen = grid.lines[next].top } else { chosen = bottom }
        }
        return min(chosen ?? bottom, maxY)
    }

    /// Going back from `y`: the line top that makes the current first line the last whole line on screen. Nil at
    /// the top of the column.
    public static func backward(from y: CGFloat, viewport: CGFloat, grid: LineGrid, minY: CGFloat = 0) -> CGFloat? {
        guard y > minY + 0.5 else { return nil }
        let current = grid.firstIndex(atOrBelow: y - 0.5)
        guard current < grid.lines.count else { return max(y - viewport, minY) }
        let foot = grid.lines[current].foot
        // The smallest top from which that line is still whole at the bottom.
        let index = grid.firstIndex(atOrBelow: foot - viewport - 0.5)
        var target = index < grid.lines.count ? grid.lines[index].top : foot - viewport
        if target >= y - 0.5 {
            // The screen holds one line or less: one line back.
            target = current > 0 ? grid.lines[current - 1].top : minY
        }
        return max(target, minY)
    }
}
