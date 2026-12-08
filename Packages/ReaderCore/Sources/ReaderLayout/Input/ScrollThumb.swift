import CoreGraphics

/// The thumb of the book's scroll bar: where it stands on its track, whether a touch takes it, and the share of the
/// book it is dragged to. The same rule for a finger, a pointer and every window size.
public struct ScrollThumb: Equatable, Sendable {
    /// The height the thumb moves along: the bar's height without its insets and the thumb itself.
    public var track: CGFloat
    /// Space above the track.
    public var inset: CGFloat
    /// The thumb's own height.
    public var thumb: CGFloat
    /// How far beside the thumb a touch still takes it.
    public var slop: CGFloat

    public init(height: CGFloat, inset: CGFloat, thumb: CGFloat, slop: CGFloat = 8) {
        self.track = max(height - inset * 2 - thumb, 1)
        self.inset = inset
        self.thumb = thumb
        self.slop = slop
    }

    /// The top of the thumb for a share of the book.
    public func top(at fraction: Double) -> CGFloat { inset + track * CGFloat(min(max(fraction, 0), 1)) }

    /// True when a touch at `y` lands on the thumb standing at `fraction`; a touch beside it is left alone.
    public func takes(_ y: CGFloat, at fraction: Double) -> Bool {
        let top = top(at: fraction)
        return y >= top - slop && y <= top + thumb + slop
    }

    /// The share of the book the thumb is dragged to: where it stood when taken, moved as far as the finger moved.
    /// Wherever on the thumb the finger lands, the thumb does not jump under it, so a touch that barely moves
    /// leaves the reader where they were.
    public func fraction(grabbedAt start: Double, moved: CGFloat) -> Double {
        min(max(start + Double(moved / track), 0), 1)
    }
}
