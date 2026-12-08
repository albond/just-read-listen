import CoreText
import Foundation

/// Where characters of a set line are drawn, in every direction. A passage of right-to-left text, or one
/// that crosses from one direction into the other, does not lie between the caret offsets of its two ends: it is
/// the glyphs that show its characters, wherever the bidi algorithm put them. Built from the line's glyph runs.
public enum GlyphRects {
    /// One stretch along the line, in points from the line's origin.
    public struct Span: Hashable, Sendable {
        public var from: CGFloat
        public var to: CGFloat
    }

    /// The stretches of the line that draw the characters `range` (in the line's own string indexes). Neighbouring
    /// glyphs are merged, so a passage in one direction gives one stretch and a passage across directions one per
    /// visual piece, left to right. With `toLineEnd` everything the line draws from the start of the range on is
    /// included, the hyphen a broken word ends with too.
    public static func spans(of range: Range<Int>, on line: CTLine, toLineEnd: Bool = false) -> [Span] {
        var pieces: [Span] = []
        for run in glyphRuns(of: line) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let runRange = CTRunGetStringRange(run)
            guard runRange.location + runRange.length > range.lowerBound,
                  toLineEnd || runRange.location < range.upperBound else { continue }
            var indexes = [CFIndex](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &indexes)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetAdvances(run, CFRange(), &advances)
            for glyph in 0..<count {
                let index = indexes[glyph]
                guard index >= range.lowerBound, toLineEnd || index < range.upperBound else { continue }
                let left = positions[glyph].x, right = left + advances[glyph].width
                pieces.append(Span(from: min(left, right), to: max(left, right)))
            }
        }
        guard !pieces.isEmpty else { return [] }
        pieces.sort { $0.from < $1.from }
        var merged: [Span] = [pieces[0]]
        for piece in pieces.dropFirst() {
            // Glyphs that touch, or nearly (a justified gap is part of the passage), make one stretch.
            if piece.from <= merged[merged.count - 1].to + 0.5 {
                merged[merged.count - 1].to = max(merged[merged.count - 1].to, piece.to)
            } else {
                merged.append(piece)
            }
        }
        return merged
    }

    /// The edge of the glyph that draws character `index` on the side where the text goes on after it: its right
    /// edge in left-to-right text, its left edge in right-to-left text, and which of the two it is. Nil when the line
    /// does not draw it.
    public static func endEdge(of index: Int, on line: CTLine) -> (x: CGFloat, rightToLeft: Bool)? {
        for run in glyphRuns(of: line) {
            let runRange = CTRunGetStringRange(run)
            guard index >= runRange.location, index < runRange.location + runRange.length else { continue }
            let count = CTRunGetGlyphCount(run)
            var indexes = [CFIndex](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &indexes)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetAdvances(run, CFRange(), &advances)
            let rtl = CTRunGetStatus(run).contains(.rightToLeft)
            // The glyph of the character, or of the cluster that holds it.
            var best: Int?
            for glyph in 0..<count where indexes[glyph] <= index {
                if best == nil || indexes[glyph] > indexes[best!] { best = glyph }
            }
            guard let glyph = best else { continue }
            return (rtl ? positions[glyph].x : positions[glyph].x + advances[glyph].width, rtl)
        }
        return nil
    }

    /// The character under a point `x` along the line, in the line's own string indexes: the glyph whose box holds
    /// the point, in any direction; nearest glyph when the point is beside them all. Nil for an empty line.
    public static func index(at x: CGFloat, on line: CTLine) -> Int? {
        var nearest: (distance: CGFloat, index: Int)?
        for run in glyphRuns(of: line) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var indexes = [CFIndex](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &indexes)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetAdvances(run, CFRange(), &advances)
            for glyph in 0..<count {
                let left = positions[glyph].x, right = left + advances[glyph].width
                if x >= min(left, right), x < max(left, right) { return indexes[glyph] }
                let distance = x < left ? left - x : x - right
                if nearest == nil || distance < nearest!.distance { nearest = (distance, indexes[glyph]) }
            }
        }
        return nearest?.index
    }

    private static func glyphRuns(of line: CTLine) -> [CTRun] {
        (CTLineGetGlyphRuns(line) as? [CTRun]) ?? []
    }
}
