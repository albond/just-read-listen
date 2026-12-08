import ReaderLayout
import SwiftUI

/// Makes a scroll of the reading column come to rest with a whole line at the top of the text. It changes where
/// the deceleration ends, so the flick itself lands on a line boundary: nothing jumps after the text stops.
/// A slow release rests on the nearer line; a flick on the next line in the direction it moves.
nonisolated struct LineRestBehavior: ScrollTargetBehavior {
    /// The line tops of the column the scroll view shows.
    let grid: LineGrid
    /// The column height at the top of the text when the scroll is at its end.
    let maxY: CGFloat
    /// Height of the text area between the bands of paper.
    let viewport: CGFloat
    /// Off during auto-scroll, a page turn, a new layout and moves the reader did not make.
    let enabled: Bool

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard enabled, !grid.isEmpty else { return }
        // Measured on the device: the target's top edge is the height of the content at the top of the visible
        // area below the content inset, which is the column height at the top of the text (the space above the
        // first line is covered by the band of paper). The velocity comes in points per millisecond.
        let y = target.rect.minY
        let rested = LineSnap.rest(predicted: y, velocity: context.velocity.dy * 1000, grid: grid, maxY: maxY, viewport: viewport)
        target.rect.origin.y = rested
    }
}
