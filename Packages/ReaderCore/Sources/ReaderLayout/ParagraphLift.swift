import CoreGraphics
import Foundation

/// The paragraph lifted after a jump (Go back, the continue choice, a find, the contents): it lifts
/// off the page on a glass plate, hovers and settles back, so the eye finds where the jump landed. With Reduce Motion
/// a tint fades in and out instead. One lift per jump; nothing else (page turns, scrolling, the voice) lifts.
public struct ParagraphLift: Equatable, Sendable {
    /// Counts the lifts, so the same paragraph lifted twice is seen twice.
    public let number: Int
    public let chapter: Int
    /// The block (the paragraph) of the chapter.
    public let block: Int
    /// In a book of fixed pages: the character the jump landed on (a find), whose lines lift instead of the top
    /// band of the page; nil for the top band, and always nil in a book of text, where the paragraph lifts.
    public let offset: Int?
    public let requested: Date
    /// The view started drawing it: it is not dropped for being late any more.
    public internal(set) var started = false

    /// The plate lifts (scale and shadow), hovers, settles: about a second and a quarter in all.
    public static let rise: TimeInterval = 0.25
    public static let hover: TimeInterval = 0.6
    public static let settle: TimeInterval = 0.35
    /// How much larger the lifted plate is.
    public static let scale: CGFloat = 1.015
    /// Reduce Motion: the tint fades in, then out.
    public static let tintIn: TimeInterval = 0.2
    public static let tintOut: TimeInterval = 0.8
    /// A lift the page has not started within this time is dropped: the jump landed where the paragraph is not
    /// shown (a picture, a book of fixed pages) and a later relayout must not lift it out of the blue.
    public static let wait: TimeInterval = 3

    /// How long the whole effect lasts.
    public static func duration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? tintIn + tintOut : rise + hover + settle
    }
}

/// The reader's one pending or playing lift.
public struct ParagraphLiftState: Equatable, Sendable {
    public private(set) var current: ParagraphLift?
    private var count = 0

    public init() {}

    /// A jump asks to lift a paragraph. A second ask for the paragraph already waiting or lifting changes nothing,
    /// so a jump that is followed by an explicit lift of the same place (the continue choice) lifts it once.
    /// Returns whether a new lift was set.
    @discardableResult
    public mutating func request(chapter: Int, block: Int, offset: Int? = nil, at now: Date = .now) -> Bool {
        if let current, current.chapter == chapter, current.block == block, current.offset == offset,
           current.started || now.timeIntervalSince(current.requested) < ParagraphLift.wait {
            return false
        }
        count += 1
        current = ParagraphLift(number: count, chapter: chapter, block: block, offset: offset, requested: now)
        return true
    }

    /// The lift the page may start now: one asked for within `ParagraphLift.wait`, or one already playing.
    public func pending(at now: Date = .now) -> ParagraphLift? {
        guard let current, current.started || now.timeIntervalSince(current.requested) < ParagraphLift.wait else { return nil }
        return current
    }

    public mutating func started(_ number: Int) {
        if current?.number == number { current?.started = true }
    }

    public mutating func ended(_ number: Int) {
        if current?.number == number { current = nil }
    }

    /// Drops a lift that was never started in time.
    public mutating func expire(at now: Date = .now) {
        if let current, !current.started, now.timeIntervalSince(current.requested) >= ParagraphLift.wait { self.current = nil }
    }
}

extension ParagraphLift {
    /// The plate around a band of lines: grown by `inset` to the sides and a third of it above and below, kept
    /// inside `bounds` (the part of the page or screen in sight, the room between paragraphs), its edges moved
    /// inward onto the pixel grid so the lines drawn again on it fall exactly where they are on the page. Nil when
    /// nothing of it is left.
    public static func plate(band: CGRect, inset: CGFloat, bounds: CGRect = .infinite, scale: CGFloat = 1) -> CGRect? {
        let grown = band.insetBy(dx: -max(inset, 0), dy: -max(inset, 0) / 3)
        let kept = grown.intersection(bounds)
        guard !kept.isNull, !kept.isEmpty else { return nil }
        let grid = max(scale, 1)
        let minX = (kept.minX * grid).rounded(.up) / grid, minY = (kept.minY * grid).rounded(.up) / grid
        let maxX = (kept.maxX * grid).rounded(.down) / grid, maxY = (kept.maxY * grid).rounded(.down) / grid
        guard maxX - minX >= 1, maxY - minY >= 1 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// The part of a fixed page that lifts after a jump in a book of fixed pages (PDF, DjVu, comics), whose pages have
/// no paragraphs the reader set: the band across the top of the page in sight, or the lines of the place the jump
/// named (a find) when the page's text says where they are.
public enum PageLiftBand {
    /// How much of the height in sight the top band takes.
    public static let share: CGFloat = 0.25
    /// The band over the lines of a target reaches this share of their height above and below them.
    public static let targetPadding: CGFloat = 0.5

    /// The band, in the coordinates of `page` (where the page is drawn) and `sight` (the part of the screen in
    /// sight in the same coordinates): the page's whole width in sight; down from the top of what is in sight of
    /// the page, or around `target` when that is in sight. Nil when the page is not in sight.
    public static func band(page: CGRect, sight: CGRect, target: CGRect? = nil) -> CGRect? {
        let seen = page.intersection(sight)
        guard !seen.isNull, seen.width >= 1, seen.height >= 1 else { return nil }
        if let target, !target.isNull, target.height > 0 {
            let pad = target.height * targetPadding
            let around = CGRect(x: seen.minX, y: target.minY - pad, width: seen.width, height: target.height + 2 * pad).intersection(seen)
            if !around.isNull, around.height >= 1 { return around }
        }
        let height = min(seen.height, sight.height * share)
        return CGRect(x: seen.minX, y: seen.minY, width: seen.width, height: height)
    }

    /// How far a hand scroll may leave the column from the place it keeps: the place follows the scroll in steps
    /// of this share of a page.
    public static let placeStep: CGFloat = 0.01

    /// Whether the column of pages stands at the reader's place, so a lift may start: its top is at the place
    /// (`place`, in column points), or as near as the place kept by a hand scroll follows it (a step of a page of
    /// `pageHeight`), or where it was scrolled to bring a find into sight (`revealed`) after the jump.
    public static func columnLanded(top: CGFloat, place: CGFloat, pageHeight: CGFloat, revealed: CGFloat?) -> Bool {
        if let revealed, abs(top - revealed) < 1 { return true }
        return abs(top - place) < 1 + max(pageHeight, 0) * placeStep * 1.1
    }

    /// How round the corners of a page's plate are: a share of the page's width on screen, so it grows with it.
    public static func corner(pageWidth: CGFloat) -> CGFloat { min(max(pageWidth * 0.02, 4), 16) }
}

/// Where a paragraph stands among the set lines on screen.
public enum ParagraphBand {
    /// One set line: its top, where the next line starts, and the first and last blocks it shows.
    public struct Line: Sendable {
        public var top: CGFloat
        public var bottom: CGFloat
        public var firstBlock: Int
        public var lastBlock: Int

        public init(top: CGFloat, bottom: CGFloat, firstBlock: Int, lastBlock: Int) {
            self.top = top
            self.bottom = bottom
            self.firstBlock = firstBlock
            self.lastBlock = lastBlock
        }
    }

    /// The clear room around a paragraph: from the bottom of the nearest line above it that shows only earlier
    /// blocks to the top of the nearest line below it that shows only later ones, so a plate kept inside it never
    /// takes a piece of the next paragraph along. Unbounded on a side with no such line.
    public static func room(of block: Int, in lines: some Sequence<Line>) -> ClosedRange<CGFloat> {
        var above = -CGFloat.infinity, below = CGFloat.infinity
        for line in lines {
            if line.lastBlock < block { above = max(above, line.bottom) }
            if line.firstBlock > block { below = min(below, line.top) }
        }
        return above <= below ? above...below : -CGFloat.infinity...CGFloat.infinity
    }

    /// From the top of the first line that shows `block` to the bottom of the last one; nil when none does.
    public static func band(of block: Int, in lines: some Sequence<Line>) -> ClosedRange<CGFloat>? {
        var top = CGFloat.infinity, bottom = -CGFloat.infinity
        for line in lines where line.firstBlock <= block && line.lastBlock >= block {
            top = min(top, line.top)
            bottom = max(bottom, line.bottom)
        }
        return top <= bottom ? top...bottom : nil
    }
}
