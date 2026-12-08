import Foundation

/// When the places of the books being read go out: a page turn keeps
/// the place on this device only, and the place is published when reading stops (the voice paused or stopped, the
/// app left the front, the screen locked, the Mac went to sleep, a foldable folded or opened, the book closed,
/// another book opened), after the page rested a little while (`idleInterval`, a setting), or, while reading goes
/// on without a stop, once in a while all the same. `held` is the engine's set of books whose place stays here.
public struct ReadingStops: Sendable, Hashable {
    /// How long the page rests before its reading counts as stopped and its place goes out, unless the setting
    /// says otherwise.
    public static let idleStop: TimeInterval = 30
    /// The choices the setting offers, in seconds.
    public static let idleChoices: [Int] = [15, 30, 60, 120, 180]
    /// How long reading goes on before its place is published without a stop.
    public static let safetyPublish: TimeInterval = 12 * 60
    /// How often the place goes out while the voice reads without stopping, unless the setting says otherwise: so
    /// "Listen here" on another device goes on from the sentence being read, not from where the voice started.
    public static let voiceStop: TimeInterval = 30

    /// The books being read, with when their place was last published or reading began.
    public private(set) var readingSince: [UUID: Date] = [:]
    /// When the place in each book being read was last saved.
    public private(set) var lastSave: [UUID: Date] = [:]

    /// How long the page rests before its place goes out: the user's setting.
    public var idleInterval: TimeInterval = Self.idleStop
    /// How often the place goes out while the voice reads on: the user's setting (`idleChoices` too).
    public var voiceInterval: TimeInterval = Self.voiceStop
    /// How many times faster than the wall clock the place-publishing waits run: 1 for every reader; a test stand
    /// compresses time with a larger factor (`-standTimeScale`), so "a quarter of an hour of reading" or "the page
    /// rested" happen within a session. Only these waits are scaled, never the sync or the reader's other clocks.
    public var timeScale: Double = 1 {
        didSet { timeScale = Self.validScale(timeScale) }
    }

    public init() {}

    /// A wait of `interval` wall-clock seconds as it runs under `scale` (1 or more; anything else counts as 1).
    public static func compressed(_ interval: TimeInterval, by scale: Double) -> TimeInterval {
        interval / validScale(scale)
    }

    private static func validScale(_ scale: Double) -> Double {
        scale.isFinite && scale >= 1 ? scale : 1
    }

    /// How much longer the page has to rest, after the reader last moved `idleFor` ago, before its place goes out;
    /// zero when it is due now. Nil while the voice plays or the text moves by itself: their next saved place arms
    /// the timer again. A paused voice does not count, so reading by hand beside it still goes out.
    public static func restLeft(idleFor: TimeInterval, interval: TimeInterval, voicePlaying: Bool = false,
                                autoScrolling: Bool = false) -> TimeInterval? {
        guard !voicePlaying, !autoScrolling else { return nil }
        return max(0, interval - idleFor)
    }

    /// The reader saved its place after real reading. Returns true when the place goes out now: reading went on
    /// for a quarter of an hour or so without a stop, or, while the voice reads (`voice`), for `voiceInterval`
    /// since the place last went out.
    public mutating func saved(_ id: UUID, at now: Date, held: inout Set<UUID>, voice: Bool = false) -> Bool {
        lastSave[id] = now
        if held.insert(id).inserted, readingSince[id] == nil { readingSince[id] = now }
        let every = voice ? voiceInterval : Self.safetyPublish
        guard let since = readingSince[id], now.timeIntervalSince(since) >= Self.compressed(every, by: timeScale) else { return false }
        readingSince[id] = now
        held.remove(id)
        return true
    }

    /// Reading stopped in one book. Returns true when it held a place that now goes out.
    public mutating func stopped(_ id: UUID, held: inout Set<UUID>) -> Bool {
        readingSince[id] = nil
        lastSave[id] = nil
        return held.remove(id) != nil
    }

    /// Reading stopped everywhere: the app left the front, the screen locked, the Mac is going to sleep. Returns
    /// true when any place was held.
    public mutating func stoppedAll(held: inout Set<UUID>) -> Bool {
        let any = !held.isEmpty
        held = []
        readingSince = [:]
        lastSave = [:]
        return any
    }

    /// Books whose page rested for `idleInterval` stopped being read, though nothing said so (a Mac left open).
    /// Returns those whose place now goes out.
    @discardableResult
    public mutating func idle(at now: Date, held: inout Set<UUID>) -> Set<UUID> {
        var out: Set<UUID> = []
        for (id, saved) in lastSave where now.timeIntervalSince(saved) >= Self.compressed(idleInterval, by: timeScale) {
            lastSave[id] = nil
            readingSince[id] = nil
            if held.remove(id) != nil { out.insert(id) }
        }
        return out
    }
}
