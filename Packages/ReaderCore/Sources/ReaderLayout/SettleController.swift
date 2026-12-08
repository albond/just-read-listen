import Foundation

/// How long a window's geometry must stay still before the reader lays its text out again.
public struct SettleTiming: Equatable, Sendable {
    /// Quiet over the whole input tuple before a change is committed: a foldable's size, posture, fold and inset
    /// updates, and the steps of a drag without a resize signal, merge into one commit.
    public var quiet: TimeInterval
    /// The first commit waits for every input to be reported, but no longer than this (one frame and 50 ms on a
    /// device with a hinge); a commit at the cap is provisional.
    public var firstCommitCap: TimeInterval
    /// A commit within this time of a size change that came without a resize signal is provisional; it becomes
    /// final after this much quiet.
    public var provisionalQuiet: TimeInterval

    public init(quiet: TimeInterval = 0.15, firstCommitCap: TimeInterval = 1.0 / 60 + 0.05, provisionalQuiet: TimeInterval = 1) {
        self.quiet = quiet
        self.firstCommitCap = firstCommitCap
        self.provisionalQuiet = provisionalQuiet
    }

    public static let standard = SettleTiming()
}

/// Decides when one window's geometry is committed: a commit lays the text out once, with the place unchanged.
/// Times are plain seconds from any clock the caller keeps.
public struct SettleController<Value: Equatable & Sendable>: Sendable {
    public struct Commit: Equatable, Sendable {
        public var value: Value
        /// False for a commit made before the inputs had settled for sure: it is shown, never stored.
        public var isFinal: Bool
    }

    public let timing: SettleTiming
    /// The last commit; nil until the first.
    public private(set) var committed: Commit?
    private var latest: Value?
    private var complete = false
    private var firstSeen: TimeInterval?
    private var lastChange: TimeInterval = 0
    /// The last change came while a resize signal was on, or one ended since: it needs no provisional stage.
    private var signalled = false
    private var resizing = false
    private var resizeJustEnded = false
    public private(set) var isActive = true

    public init(timing: SettleTiming = .standard) {
        self.timing = timing
    }

    /// A change is waiting: the inputs differ from the committed ones, a resize is under way, or nothing was
    /// committed yet. While it waits the page on screen stays as it is.
    public var isPending: Bool {
        guard let latest else { return false }
        return resizing || committed?.value != latest
    }

    /// The inputs as they are now. `complete` is false while some input has not been reported yet.
    public mutating func report(_ value: Value, complete: Bool, at now: TimeInterval) {
        if firstSeen == nil { firstSeen = now }
        if latest != value {
            latest = value
            lastChange = now
            signalled = resizing
        }
        self.complete = complete
    }

    public mutating func resizeBegan(at now: TimeInterval) {
        resizing = true
        signalled = true
    }

    public mutating func resizeEnded(at now: TimeInterval) {
        guard resizing else { return }
        resizing = false
        resizeJustEnded = true
        signalled = true
    }

    public mutating func setActive(_ active: Bool, at now: TimeInterval) {
        isActive = active
    }

    /// When `tick` may next have something to commit; nil when only a new event can bring one.
    public func nextCheck(after now: TimeInterval) -> TimeInterval? {
        guard isActive, !resizing, let latest else { return nil }
        guard let committed else {
            return complete ? now : (firstSeen ?? now) + timing.firstCommitCap
        }
        if committed.value != latest { return resizeJustEnded ? now : lastChange + timing.quiet }
        if !committed.isFinal { return max(lastChange + timing.provisionalQuiet, now) }
        return nil
    }

    /// Commits what is due at `now`, if anything.
    public mutating func tick(at now: TimeInterval) -> Commit? {
        guard isActive, !resizing, let latest else { return nil }
        let quietFor = now - lastChange
        guard let committed else {
            guard complete || now - (firstSeen ?? now) >= timing.firstCommitCap else { return nil }
            // Every input reported: the window's first geometry is known for sure. At the cap it is a guess.
            return commit(latest, final: complete)
        }
        if committed.value != latest {
            if resizeJustEnded {
                resizeJustEnded = false
                return commit(latest, final: complete)
            }
            guard quietFor >= timing.quiet else { return nil }
            return commit(latest, final: complete && (signalled || quietFor >= timing.provisionalQuiet))
        }
        resizeJustEnded = false
        if !committed.isFinal, complete, signalled || quietFor >= timing.provisionalQuiet {
            return commit(latest, final: true)
        }
        return nil
    }

    private mutating func commit(_ value: Value, final: Bool) -> Commit {
        let made = Commit(value: value, isFinal: final)
        committed = made
        return made
    }
}
