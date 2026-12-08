/// What other apps' sound does while the book is read aloud. Stored on this device only (never synced).
///
/// A mixable audio session (`quieter` and `playAlong`) cannot be the system's Now Playing app: the lock screen,
/// Control Center, headphones and the watch may then control the other app instead of the book.
public enum OtherSounds: String, Sendable, CaseIterable {
    /// Other apps' sound is paused while the book is read, and another app's sound pauses the book.
    case pause
    /// Other apps' sound goes on, made quieter while the book is read.
    case quieter
    /// Other apps' sound goes on at its own level, and it never stops the book.
    case playAlong

    /// The defaults key this build writes.
    public static let key = "speech.otherSounds"
    /// The key older builds read and wrote: true for `quieter`, false for `pause`. It is still written, so an
    /// older build on this device keeps the nearest choice.
    public static let legacyKey = "speech.lowersOthers"

    /// The choice stored by any build: this build's value when there is one, else the older on/off switch.
    public init(stored raw: String?, legacyLowersOthers: Bool) {
        if let raw, let value = OtherSounds(rawValue: raw) {
            self = value
        } else {
            self = legacyLowersOthers ? .quieter : .pause
        }
    }

    /// The value for the older key: an older build has no "play along", so it keeps other sound playing, quieter.
    public var legacyLowersOthers: Bool { self != .pause }

    /// The session mixes with other apps' sound, so they do not pause it and it does not pause them.
    public var mixes: Bool { self != .pause }

    /// Other apps' sound is made quieter while the book is read.
    public var ducks: Bool { self == .quieter }

    /// A mixable session may lose Now Playing and the remote commands to another app.
    public var mayLoseNowPlaying: Bool { mixes }
}

/// Remembers whether the reading was paused by an audio interruption (a call, another app's sound), so it resumes
/// when the interruption ends only if the system says so and nobody paused or played it meanwhile.
public struct InterruptionPause: Sendable, Equatable {
    public private(set) var pausedByInterruption = false

    public init() {}

    /// An interruption began. True: the reading was playing and must pause now.
    public mutating func began(playing: Bool) -> Bool {
        guard playing else { return false }
        pausedByInterruption = true
        return true
    }

    /// The interruption ended. True: resume the reading, which is still paused by that interruption.
    public mutating func ended(shouldResume: Bool, stillPaused: Bool) -> Bool {
        defer { pausedByInterruption = false }
        return shouldResume && pausedByInterruption && stillPaused
    }

    /// The reader paused, played, started or stopped the reading: an interruption that ends later never resumes it.
    public mutating func userActed() {
        pausedByInterruption = false
    }
}

/// Tries to activate the audio session again for a short, bounded time: right after an interruption the system can
/// refuse for a moment while the other app lets go.
public enum SessionActivation {
    /// How long Play keeps trying before it tells the reader why nothing is heard.
    public static let limit: Duration = .seconds(2)
    /// The wait between tries.
    public static let interval: Duration = .milliseconds(250)

    /// Calls `attempt` until it returns true, at most once at the start and then once per `interval` while `limit`
    /// lasts. False when every try failed or the task was cancelled. Runs on the caller's actor.
    public static func retry(isolation: isolated (any Actor)? = #isolation, limit: Duration = limit, interval: Duration = interval,
                             sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                             attempt: () -> Bool) async -> Bool {
        let tries = interval > .zero ? Int((limit / interval).rounded(.down)) + 1 : 1
        for index in 0..<max(tries, 1) {
            if index > 0 {
                await sleep(interval)
                if Task.isCancelled { return false }
            }
            if attempt() { return true }
        }
        return false
    }
}

/// Where "Listen from here" starts.
public enum ListenStart {
    /// A place in a chapter: block and UTF-16 offset in it.
    public typealias Place = (block: Int, offset: Int)

    /// The place where listening last stopped when it is on the screen, else nil (the reading starts at the top of
    /// the screen). `end` is the first line below the screen, nil when it is not known yet; then only the block at
    /// the top of the screen counts as on it.
    public static func resume(stopped: (chapter: Int, place: Place)?, chapter: Int, start: Place, end: Place?) -> Place? {
        guard let stopped, stopped.chapter == chapter else { return nil }
        let place = stopped.place
        guard place >= start else { return nil }
        if let end, end > start { return place < end ? place : nil }
        return place.block == start.block ? place : nil
    }
}
