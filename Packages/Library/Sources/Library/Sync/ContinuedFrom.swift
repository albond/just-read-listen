import Foundation
import ReaderCore

/// The note a reader shows when it opened at the place another device left: where the place came from, and the way
/// back to this device's own saved place ("Go back"), named by device, chapter, first words and age.
public struct ContinuedFrom: Sendable, Equatable {
    /// The other device's place the reader opened at.
    public var from: DevicePlace
    /// This device's own saved place, where "Go back" returns: an undo of the move, not the screen it left.
    public var back: DevicePlace

    /// Nil when there is nothing to say about the place the book opened at. `shows` tells whether a place is on the screen now.
    public init?(current: DevicePlace?, places: [DevicePlace], shows: (ReadingPosition) -> Bool) {
        guard let current, !current.isThisDevice, shows(current.position),
              let real = places.first(where: { $0.isThisDevice && $0.isCurrent }) else { return nil }
        // The latest tentative position can be newer than the qualified one.
        let newer = places.filter { $0.isThisDevice && !$0.isCurrent && $0.at > real.at }.max { $0.at < $1.at }
        let mine = newer ?? real
        guard !shows(mine.position) else { return nil }
        from = current
        back = mine
    }

    /// The first words of a place's paragraph, to name it: at most `words` whole words, with "…" when cut.
    public static func firstWords(of position: ReadingPosition, words: Int = 6) -> String {
        // A row of dots or asterisks between scenes names nothing.
        guard hasWords(position.snippet) else { return "" }
        let all = position.snippet.split(whereSeparator: \.isWhitespace)
        guard !all.isEmpty else { return "" }
        // A snippet as long as the readers keep may end in the middle of a word: that word is left out.
        let cut = position.snippet.count >= snippetLength && position.snippet.last?.isWhitespace == false && all.count > 1
        let whole = cut ? all.dropLast() : all[...]
        let kept = whole.prefix(words)
        let text = kept.joined(separator: " ")
        return kept.count < all.count ? text + "…" : text
    }

    /// Whether a paragraph's first characters hold any word: false for a scene divider ("* * *", "· · ·", "———").
    public static func hasWords(_ snippet: String) -> Bool {
        snippet.contains { $0.isLetter || $0.isNumber }
    }

    /// How many characters of its paragraph a place keeps (`ReadingPosition.snippet`, `FilePos.sn`).
    static let snippetLength = 48
}
