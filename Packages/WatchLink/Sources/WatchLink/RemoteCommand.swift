import Foundation

/// What the watch asks the phone to do.
public enum RemoteCommand: Codable, Hashable, Sendable {
    case togglePlay
    /// The sentence before (-1) or after (+1) the one being read.
    case sentence(Int)
    /// The chapter before (-1) or after (+1); back goes first to the start of the chapter being read.
    case chapter(Int)
    /// Read aloud from the start of this chapter, picked in the list.
    case goToChapter(Int)
    /// A new reading speed.
    case speed(Double)
    /// A sleep timer of the earlier choices: 15 or 30 minutes, the end of the chapter, or off.
    case sleep(SleepSetting)
    /// A sleep timer of any length. A phone from before it does not know this command and drops it, so the
    /// choices it knows go as `sleep` (see `sleepTimer(for:)`).
    case sleepTimer(SleepChoice)
    /// Open a book on the phone and read it aloud from its place.
    case listen(UUID)
    /// iPhone's output volume, 0...1. A phone from before does not know this command and drops it unanswered; the
    /// watch then shows the phone's own level again.
    case volume(Double)
    /// Send the state again; the watch asks when it starts.
    case refresh

    /// The command that sets a sleep timer, or turns it off with nil: the earlier command when it says the same,
    /// so a phone from before understands it too.
    public static func sleepTimer(for choice: SleepChoice?) -> RemoteCommand {
        guard let choice = choice?.clamped else { return .sleep(.off) }
        return choice.exactSetting.map { .sleep($0) } ?? .sleepTimer(choice)
    }
}

/// A command with the moment it was given, so one that arrives late is not carried out.
public struct CommandEnvelope: Codable, Hashable, Sendable {
    public var command: RemoteCommand
    public var issued: Date
    public var id: UUID

    public init(_ command: RemoteCommand, issued: Date = .now, id: UUID = UUID()) {
        self.command = command
        self.issued = issued
        self.id = id
    }

    /// Commands older than this are dropped: a "play" delivered minutes later would surprise.
    public static let maxAge: TimeInterval = 30

    public func isFresh(at now: Date = .now, maxAge: TimeInterval = Self.maxAge) -> Bool {
        let age = now.timeIntervalSince(issued)
        // A watch clock a little ahead of the phone's is still fine.
        return age <= maxAge && age >= -maxAge
    }
}

/// What the phone's reader is doing when a command comes, as far as the command needs to know.
public struct PlaybackSnapshot: Hashable, Sendable {
    public var hasBook: Bool
    public var speaking: Bool
    public var paused: Bool
    public var chapter: Int
    public var chapterCount: Int
    /// The voice is at the very start of its chapter.
    public var atChapterStart: Bool
    public var speed: Double

    public init(hasBook: Bool, speaking: Bool, paused: Bool, chapter: Int, chapterCount: Int, atChapterStart: Bool, speed: Double) {
        self.hasBook = hasBook
        self.speaking = speaking
        self.paused = paused
        self.chapter = chapter
        self.chapterCount = chapterCount
        self.atChapterStart = atChapterStart
        self.speed = speed
    }
}

/// What the phone does with a command, in the words of its narrator.
public enum NarratorAction: Hashable, Sendable {
    /// Start reading from the first sentence on the screen.
    case startHere
    case togglePause
    case skipSentence(Int)
    /// Start reading at the beginning of a chapter.
    case startChapter(Int)
    case setSpeed(Double)
    /// Set iPhone's output volume, 0...1.
    case setVolume(Double)
    /// Set the sleep timer, or turn it off with nil.
    case setSleep(SleepChoice?)
    case openAndListen(UUID)
    case sendState
    case none
}

public enum CommandMapper {
    /// Turns a command into what the narrator should do now. A command that makes no sense in the present state
    /// (no book open, the last chapter) does nothing rather than something unexpected.
    public static func action(for command: RemoteCommand, in state: PlaybackSnapshot) -> NarratorAction {
        switch command {
        case .refresh:
            return .sendState
        case .listen(let id):
            return .openAndListen(id)
        case .togglePlay:
            guard state.hasBook else { return .none }
            return state.speaking ? .togglePause : .startHere
        case .sentence(let direction):
            guard state.hasBook, state.speaking, direction != 0 else { return .none }
            return .skipSentence(direction > 0 ? 1 : -1)
        case .chapter(let direction):
            guard state.hasBook, direction != 0, state.chapterCount > 0 else { return .none }
            if direction > 0 {
                let next = state.chapter + 1
                return next < state.chapterCount ? .startChapter(next) : .none
            }
            // Back from the middle of a chapter goes to its start, as a player's previous button does.
            if state.speaking, !state.atChapterStart { return .startChapter(state.chapter) }
            return state.chapter > 0 ? .startChapter(state.chapter - 1) : .startChapter(0)
        case .goToChapter(let chapter):
            guard state.hasBook, state.chapterCount > 0, (0..<state.chapterCount).contains(chapter) else { return .none }
            return .startChapter(chapter)
        case .speed(let speed):
            let target = Speed.clamp(speed)
            return target == Speed.clamp(state.speed) ? .none : .setSpeed(target)
        case .sleep(let setting):
            return state.speaking ? .setSleep(SleepChoice(setting)) : .none
        case .sleepTimer(let choice):
            return state.speaking ? .setSleep(choice.clamped) : .none
        case .volume(let level):
            // The volume is iPhone's, book or no book; a level that is no number sets nothing.
            return VolumeLevel.clamp(level).map { .setVolume($0) } ?? .none
        }
    }
}

/// The reading speeds: from half to three times the usual pace, in twentieths (0.05). A speed in tenths, as an
/// earlier watch or phone sends it, is on this grid too.
public enum Speed {
    public static let range: ClosedRange<Double> = 0.5...3
    public static let step = 0.05

    /// The nearest twentieth inside the range.
    public static func clamp(_ speed: Double) -> Double {
        guard speed.isFinite else { return 1 }
        let rounded = (speed * 20).rounded() / 20
        return min(max(rounded, range.lowerBound), range.upperBound)
    }

    /// A number of steps faster (positive) or slower.
    public static func stepped(_ speed: Double, by steps: Int) -> Double {
        clamp(speed + Double(steps) * step)
    }

    /// The decimals a speed is shown with: one for a tenth (1.1, 2.0), two otherwise (1.25, 1.05), so a speed
    /// is never shown rounded to another one. The same on the strip, the Listen panel, the speed menu and the watch.
    public static func fractionDigits(_ speed: Double) -> Int {
        let tenths = speed * 10
        return abs(tenths - tenths.rounded()) < 1e-6 ? 1 : 2
    }

    /// The speed as a number without its "×", in the reader's locale ("1.25", "1,25").
    public static func number(_ speed: Double, locale: Locale = .autoupdatingCurrent) -> String {
        speed.formatted(.number.precision(.fractionLength(fractionDigits(speed))).locale(locale))
    }
}

/// iPhone's volume as the watch shows it: the level iPhone reports, 0...1, or none from a phone that reports none
/// (or reports something that is not a level). The volume screen's ring fills to it and its percent says it; the
/// crown sets it there in steps of 5%.
public enum VolumeLevel {
    public static let step = 0.05
    /// The level inside 0...1; nil when there is none to show.
    public static func clamp(_ level: Double?) -> Double? {
        guard let level, level.isFinite else { return nil }
        return min(max(level, 0), 1)
    }

    /// The part of the ring the level fills: an empty ring while the level is unknown.
    public static func fraction(_ level: Double?) -> Double {
        clamp(level) ?? 0
    }

    /// The nearest step (twentieth) inside 0...1, so a level iPhone reports (0.6000000238 from its Float) is on the
    /// crown's grid; 0 for a level that is no number.
    public static func grid(_ level: Double) -> Double {
        guard level.isFinite else { return 0 }
        let rounded = (level * 20).rounded() / 20
        return min(max(rounded, 0), 1)
    }

    /// A number of steps louder (positive) or quieter.
    public static func stepped(_ level: Double, by steps: Int) -> Double {
        grid(grid(level) + Double(steps) * step)
    }
}
