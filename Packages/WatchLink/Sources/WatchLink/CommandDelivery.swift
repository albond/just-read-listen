import Foundation

/// How long the watch keeps trying to get a command to the phone before it says the phone did not answer. A
/// setting on the phone, sent to the watch beside the state (`RemoteCodec.commandWindowKey`).
public enum CommandWindow {
    public static let standard: TimeInterval = 5
    public static let range: ClosedRange<TimeInterval> = 2...15
    /// How often a command not yet answered is sent again within the window.
    public static let retryInterval: TimeInterval = 1.5

    public static func clamp(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return standard }
        return min(max(seconds.rounded(), range.lowerBound), range.upperBound)
    }

    /// The oldest command the phone still carries out, by the window the watch sent beside it: the watch has said
    /// "no answer" for anything older, so a late copy is dropped rather than undoing the press the reader made
    /// after it. A second of slack for clocks. A watch from before sends no window and never says "no answer":
    /// its commands keep `CommandEnvelope.maxAge`.
    public static func phoneMaxAge(_ watchWindow: TimeInterval?) -> TimeInterval {
        watchWindow.map { clamp($0) + 1 } ?? CommandEnvelope.maxAge
    }
}

/// One command the watch sent and is waiting to hear about. The phone answers every command it receives with its
/// id (`RemoteCodec.ack`); until then the command is sent again every `CommandWindow.retryInterval`, with the same
/// id so the phone carries it out once, and after the window the watch says the phone did not answer.
public struct CommandDelivery: Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        /// Sent, not yet answered.
        case pending
        /// The phone said it has the command.
        case confirmed
        /// The window passed without an answer.
        case unanswered
    }

    public let envelope: CommandEnvelope
    public let sentAt: Date
    public let window: TimeInterval
    public private(set) var lastTry: Date
    public private(set) var tries = 1
    public private(set) var acknowledged = false

    public init(_ envelope: CommandEnvelope, sentAt: Date = .now, window: TimeInterval = CommandWindow.standard) {
        self.envelope = envelope
        self.sentAt = sentAt
        self.window = CommandWindow.clamp(window)
        lastTry = sentAt
    }

    public var deadline: Date { sentAt.addingTimeInterval(window) }

    public func status(at now: Date = .now) -> Status {
        if acknowledged { return .confirmed }
        return now < deadline ? .pending : .unanswered
    }

    /// True when the command should go once more: still unanswered, inside the window, and a retry interval since
    /// the last try.
    public func shouldRetry(at now: Date = .now) -> Bool {
        status(at: now) == .pending && now.timeIntervalSince(lastTry) >= CommandWindow.retryInterval
    }

    public mutating func retried(at now: Date = .now) {
        lastTry = now
        tries += 1
    }

    /// Takes in the phone's answer; an answer to another command, or one that comes after the window, changes nothing.
    @discardableResult
    public mutating func acknowledge(_ id: UUID, at now: Date = .now) -> Bool {
        guard id == envelope.id, status(at: now) == .pending else { return false }
        acknowledged = true
        return true
    }
}

/// The ids of the commands the phone has carried out lately, so one that arrives twice (sent again by the watch,
/// or once as a message and once queued) is carried out once: a play or pause is never toggled back.
public struct SeenCommands: Sendable {
    private var order: [UUID] = []
    private var ids: Set<UUID> = []
    public let limit: Int

    public init(limit: Int = 64) {
        self.limit = max(1, limit)
    }

    /// True the first time an id is seen, false for a repeat.
    public mutating func firstTime(_ id: UUID) -> Bool {
        guard ids.insert(id).inserted else { return false }
        order.append(id)
        if order.count > limit { ids.remove(order.removeFirst()) }
        return true
    }
}
