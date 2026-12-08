import Foundation

/// How long a change made here waits before a sync sends it. Changes that come in bursts (pages turned, several
/// books changed at once) are gathered: each waits `quiet` after the last one, and the first never waits longer
/// than `cap`. An explicit single action (a status, a removal, a cover, a note) is something the reader expects to
/// see on the other devices at once: it goes after `explicit`.
public struct SendDelay: Sendable, Equatable {
    public var quiet: TimeInterval
    public var cap: TimeInterval
    public var explicit: TimeInterval

    public static let standard = SendDelay(quiet: 10, cap: 60, explicit: 2)

    public init(quiet: TimeInterval, cap: TimeInterval, explicit: TimeInterval) {
        self.quiet = quiet
        self.cap = cap
        self.explicit = explicit
    }

    /// Seconds to wait from `now`, for changes the first of which came at `first`; `firstExplicit` is when the first
    /// explicit single action among them came, if one did. A later change never holds an explicit one back.
    public func wait(since first: Date, firstExplicit: Date? = nil, now: Date) -> TimeInterval {
        var wait = min(quiet, cap - now.timeIntervalSince(first))
        if let firstExplicit { wait = min(wait, explicit - now.timeIntervalSince(firstExplicit)) }
        return max(0, wait)
    }
}
