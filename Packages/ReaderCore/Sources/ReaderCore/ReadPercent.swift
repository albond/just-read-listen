import Foundation

/// How much of a book was read, as one percent text for the shelf, the book's details, the reader's footer and the
/// banner that offers another device's place: the same number everywhere.
///
/// Whole percents from 1% on; under 1% one decimal, so a start reads as "0.4%", and less than that as "<0.1%".
/// "0%" only for a book not read at all, and "100%" only for the very end.
public enum ReadPercent {
    public static func text(_ fraction: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let whole = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(0))
        guard fraction.isFinite, fraction > 0 else { return 0.0.formatted(whole) }
        if fraction >= 1 { return 1.0.formatted(whole) }
        let tenths = (fraction * 1000).rounded()
        if tenths < 10 {
            let tenth = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(1))
            // Something was read: never "0.0%".
            if tenths < 1 { return "<" + 0.001.formatted(tenth) }
            return (tenths / 1000).formatted(tenth)
        }
        // Not the end yet: never rounded up to "100%".
        return min((fraction * 100).rounded() / 100, 0.99).formatted(whole)
    }

    /// Whether the shelf's figure, the furthest place any device reached, reads differently from the place the
    /// book is at now (the reader's footer): after going back they part, and the shelf then says which it shows.
    public static func furthestDiffers(furthest: Double, current: Double, locale: Locale = .autoupdatingCurrent) -> Bool {
        furthest > current && text(furthest, locale: locale) != text(current, locale: locale)
    }
}
