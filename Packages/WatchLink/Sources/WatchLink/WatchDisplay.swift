import Foundation

/// What the watch's sleep button shows while a timer runs: the whole minutes or the chapters left, never seconds,
/// and how much of the timer is left, for the ring along the button.
public struct SleepBadge: Hashable, Sendable {
    public enum Amount: Hashable, Sendable {
        case minutes(Int)
        case chapters(Int)
    }

    public var amount: Amount
    /// The part of the timer still to run, 0...1.
    public var fractionLeft: Double

    public init(amount: Amount, fractionLeft: Double) {
        self.amount = amount
        self.fractionLeft = fractionLeft
    }

    /// The badge for the timer `reading` has, nil while none runs or a timer of minutes has run out.
    public static func of(_ reading: NowReading, now: Date = .now) -> SleepBadge? {
        guard let choice = reading.sleepChoice else { return nil }
        if let total = choice.minutes {
            guard let ends = reading.sleepEnds, ends > now else { return nil }
            let seconds = ends.timeIntervalSince(now)
            return SleepBadge(amount: .minutes(SleepCountdown.minutesLeft(until: ends, now: now)),
                              fractionLeft: fraction(seconds, of: Double(max(total, 1)) * 60))
        }
        if let total = choice.chapters {
            let left = reading.sleepChaptersLeft ?? total
            return SleepBadge(amount: .chapters(left), fractionLeft: fraction(Double(left), of: Double(max(total, 1))))
        }
        return nil
    }

    private static func fraction(_ part: Double, of whole: Double) -> Double {
        min(max(part / whole, 0), 1)
    }
}

extension SleepCountdown {
    /// The last moment, at or before `now`, at which the whole minutes left until `end` changed: from there the
    /// count changes every 60 seconds, so a display refreshed on that beat never shows a stale minute.
    public static func minuteBeat(until end: Date, now: Date = .now) -> Date {
        end.addingTimeInterval(-Double(minutesLeft(until: end, now: now)) * 60)
    }
}

/// The chapter's place among the book's parts as the watch shows it: "#79". The book's own chapter numbers can
/// differ (authors insert or merge chapters); this position counts every part the reader cuts the book into.
public enum ChapterPosition {
    /// The position, from 1, of the part at `index`, from 0.
    public static func number(_ index: Int) -> Int { index + 1 }
}

/// A line of text too long for its width slides from its start to its end and back, with a stop at each end.
public enum Marquee {
    /// The stop at each end, in seconds.
    public static let pause: Double = 1.5
    /// How fast the text slides, in points a second.
    public static let speed: Double = 30
    /// How many times the text slides to its end and back before it rests, cut short at its end. Each slide is
    /// drawn frame by frame by the app, which on a watch is most of what it does while nothing else changes; it
    /// slides again when the text changes, the app comes forward or the wrist is raised.
    public static let rounds = 2

    /// How far the text has to slide to show its end; 0 when it fits.
    public static func overflow(text: Double, available: Double) -> Double {
        guard available > 0 else { return 0 }
        return max(text - available, 0)
    }

    /// The text slides only when it overflows and nothing asks for stillness: Reduce Motion, or the dimmed
    /// Always On screen with the wrist down.
    public static func moves(overflow: Double, reduceMotion: Bool, dimmed: Bool) -> Bool {
        overflow >= 1 && !reduceMotion && !dimmed
    }

    /// The time one slide takes, in seconds.
    public static func slide(overflow: Double) -> Double {
        overflow / speed
    }

    /// True when the text reads from right to left: its first letter is from a right-to-left script.
    public static func isRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            return rightToLeft.contains { $0.contains(scalar.value) }
        }
        return false
    }

    /// Hebrew, Arabic, Syriac, Thaana, N'Ko, Samaritan, Mandaic and their presentation forms.
    private static let rightToLeft: [ClosedRange<UInt32>] = [
        0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF,
    ]
}
