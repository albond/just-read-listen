// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/types.py (TimedString).

import Foundation

/// `TimedString`: text with optional start and end times in seconds, for word-level alignment. Upstream it is a
/// `str` subclass; here the text is a field. A nil time is upstream's `NOT_GIVEN`.
public struct TimedString: Sendable, Hashable, Codable, CustomStringConvertible {
    public var text: String
    public var startTime: Double?
    public var endTime: Double?
    public var confidence: Double?
    /// Seconds from the start of the input stream or session.
    public var startTimeOffset: Double?
    public var speakerID: String?

    public init(text: String, startTime: Double? = nil, endTime: Double? = nil, confidence: Double? = nil,
                startTimeOffset: Double? = nil, speakerID: String? = nil) {
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
        self.startTimeOffset = startTimeOffset
        self.speakerID = speakerID
    }

    public var description: String { text }
}
