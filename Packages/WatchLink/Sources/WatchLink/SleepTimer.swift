import Foundation

/// A sleep timer as the reader sets it: a number of minutes, or the end of a number of chapters (one chapter is
/// "the end of the chapter"). The phone and the watch send it, and the app keeps the last one, as a short text:
/// "minutes:60" or "chapters:10".
public enum SleepChoice: Hashable, Sendable {
    case minutes(Int)
    case chapters(Int)

    public static let minuteRange = 1...480
    public static let chapterRange = 1...99
    /// The choices every list offers before the last custom one: 15 and 30 minutes and the end of the chapter.
    public static let presets: [SleepChoice] = [.minutes(15), .minutes(30), .chapters(1)]
    /// Where the pickers for minutes and chapters start before a timer of their kind was ever chosen.
    public static let suggestedMinutes = 60
    public static let suggestedChapters = 10

    /// The same choice inside the ranges.
    public var clamped: SleepChoice {
        switch self {
        case .minutes(let count): .minutes(min(max(count, Self.minuteRange.lowerBound), Self.minuteRange.upperBound))
        case .chapters(let count): .chapters(min(max(count, Self.chapterRange.lowerBound), Self.chapterRange.upperBound))
        }
    }

    public var minutes: Int? {
        if case .minutes(let count) = self { count } else { nil }
    }

    public var chapters: Int? {
        if case .chapters(let count) = self { count } else { nil }
    }

    /// One of the fixed choices every list offers.
    public var isPreset: Bool { Self.presets.contains(self) }

    /// The choices every list offers, in the same order everywhere: 15 and 30 minutes, the end of the chapter, then
    /// the last custom choice when there is one. "Custom…" follows them in each list.
    public static func offered(custom: SleepChoice?) -> [SleepChoice] {
        guard let custom = custom?.clamped, !custom.isPreset else { return presets }
        return presets + [custom]
    }

    /// The last custom choice once `choice` is set: a preset leaves the earlier one as it was.
    public static func custom(after choice: SleepChoice, was: SleepChoice?) -> SleepChoice? {
        let choice = choice.clamped
        return choice.isPreset ? was : choice
    }

    /// Where the minute picker starts: the last choice when it counted minutes.
    public static func initialMinutes(last: SleepChoice?) -> Int {
        last?.clamped.minutes ?? suggestedMinutes
    }

    /// Where the chapter picker starts: the last choice when it counted chapters.
    public static func initialChapters(last: SleepChoice?) -> Int {
        last?.clamped.chapters ?? suggestedChapters
    }

    // MARK: Text

    public var text: String {
        switch self {
        case .minutes(let count): "minutes:\(count)"
        case .chapters(let count): "chapters:\(count)"
        }
    }

    /// A choice from its text; nil for any other text, such as one of a newer kind.
    public init?(text: String) {
        let parts = text.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let count = Int(parts[1]) else { return nil }
        switch parts[0] {
        case "minutes": self = SleepChoice.minutes(count).clamped
        case "chapters": self = SleepChoice.chapters(count).clamped
        default: return nil
        }
    }

    // MARK: The timer's choices from before

    /// The choice of a timer set the earlier way; nil for off.
    public init?(_ setting: SleepSetting) {
        switch setting {
        case .off: return nil
        case .quarter: self = .minutes(15)
        case .half: self = .minutes(30)
        case .chapter: self = .chapters(1)
        }
    }

    /// The earlier setting that means exactly this choice, when there is one.
    public var exactSetting: SleepSetting? {
        switch self {
        case .minutes(15): .quarter
        case .minutes(30): .half
        case .chapters(1): .chapter
        default: nil
        }
    }

    /// The nearest earlier setting, for a watch that knows only those: it shows a timer that counts time or one
    /// that waits for the end of a chapter, and the time left comes with the state.
    public var nearestSetting: SleepSetting {
        if let exactSetting { return exactSetting }
        switch self {
        case .minutes(let count): return count < 23 ? .quarter : .half
        case .chapters: return .chapter
        }
    }
}

extension SleepChoice: Identifiable {
    public var id: String { text }
}

extension SleepChoice: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let choice = SleepChoice(text: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown sleep timer \(text)")
        }
        self = choice
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// The chapters an "end of N chapters" timer leaves the voice to read.
public struct SleepChapters: Hashable, Sendable {
    /// The last chapter read to its end.
    public private(set) var last: Int

    /// A timer set while `chapter` is read: that chapter counts as the first.
    public init(from chapter: Int, count: Int) {
        last = chapter + max(count, 1) - 1
    }

    /// The reader went to another chapter, by the chapter list or a skip: as many chapters are left as before.
    public mutating func moved(from old: Int, to new: Int) {
        last += new - old
    }

    /// The chapters left while `chapter` is read, that one counted in.
    public func left(at chapter: Int) -> Int {
        max(last - chapter + 1, 0)
    }

    /// The voice has come to a chapter past the last one: the timer has run out.
    public func isOver(at chapter: Int) -> Bool {
        chapter > last
    }
}

public enum SleepCountdown {
    /// Whole minutes left until `end`, the minute under way counted in; 0 once it has passed.
    public static func minutesLeft(until end: Date, now: Date = .now) -> Int {
        let seconds = end.timeIntervalSince(now)
        guard seconds > 0 else { return 0 }
        return Int((seconds / 60).rounded(.up))
    }
}
