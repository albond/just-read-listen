// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tts/tts.py (ChunkedStream._main_task, SynthesizeStream._main_task).
// Telemetry, spans and metrics are left out.

import Foundation
import Synchronization

/// The retry loops of `ChunkedStream` and `SynthesizeStream`.
public enum RetryLoop {
    public typealias Sleep = @Sendable (Double) async throws -> Void
    /// Called for each failure; `recoverable` is true when another try follows (upstream's `error` event).
    public typealias ErrorHandler = @Sendable (_ error: APIError, _ recoverable: Bool) -> Void
    /// The wait before a retry, from the error and upstream's interval. Upstream always waits the interval.
    public typealias Delay = @Sendable (_ error: APIError, _ interval: Double) -> Double

    public static let taskSleep: Sleep = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    public static let upstreamDelay: Delay = { _, interval in interval }

    /// `ChunkedStream._main_task`: up to `max_retry + 1` tries of one whole request.
    ///
    /// - An attempt that returns no audio for text that is not blank fails with
    ///   `APIError("no audio frames were pushed for text: …")`.
    /// - A status error 499 ends the request quietly: the result is nil.
    /// - Only an `APIError` is retried, and only when it is retryable, `max_retry > 0` and tries are left;
    ///   any other error goes straight to the caller.
    nonisolated(nonsending) public static func chunked<Result: Sendable>(
        inputText: String,
        options: APIConnectOptions,
        sleep: Sleep = RetryLoop.taskSleep,
        delay: Delay = RetryLoop.upstreamDelay,
        onError: ErrorHandler? = nil,
        pushedDuration: (Result) -> Double,
        attempt: (_ index: Int) async throws -> Result
    ) async throws -> Result? {
        for i in 0...options.maxRetry {
            do {
                let result = try await attempt(i)
                if !PyString.strip(inputText).isEmpty && pushedDuration(result) <= 0.0 {
                    throw APIError("no audio frames were pushed for text: \(inputText)")
                }
                return result
            } catch let error as APIError {
                // 499 (Client Closed Request): close without raising
                if error.statusCode == 499 { return nil }
                let shouldRetry = error.retryable && options.maxRetry > 0 && i < options.maxRetry
                if !shouldRetry {
                    onError?(error, false)
                    throw error
                }
                onError?(error, true)
                try await sleep(delay(error, options.intervalForRetry(i)))
            }
        }
        // the loop always returns or throws on its last try
        return nil
    }

    /// What one streamed attempt has produced so far, filled in by the attempt as audio arrives.
    public final class StreamAttempt: Sendable {
        private struct State {
            var durations: [Double] = []
        }

        private let state = Mutex(State())

        public init() {}

        /// `start_segment`: a new segment begins.
        public func startSegment() { state.withLock { $0.durations.append(0) } }

        /// Audio of the current segment, in seconds.
        public func pushed(duration: Double) {
            state.withLock { s in
                if s.durations.isEmpty { s.durations.append(0) }
                s.durations[s.durations.count - 1] += duration
            }
        }

        /// `pushed_duration()`: every segment.
        public var pushedDuration: Double { state.withLock { $0.durations.reduce(0, +) } }
        /// `pushed_duration(idx=-1)`: the last segment.
        public var lastSegmentDuration: Double { state.withLock { $0.durations.last ?? 0 } }
        /// `num_segments`.
        public var numSegments: Int { state.withLock { $0.durations.count } }
    }

    /// `SynthesizeStream._main_task`: up to `max_retry + 1` tries of a streamed request. The attempt replays the
    /// whole buffered input each time, as upstream replays its input channel.
    ///
    /// - After a try, for text that is not blank: no audio in the last segment fails with
    ///   `APIError("no audio frames were pushed for text: …")`, and a segment count other than
    ///   `expectedSegments()` fails with `APIError("number of segments mismatch: …")`.
    /// - A retry happens only while no audio has been given out by the failed try.
    nonisolated(nonsending) public static func streamed(
        pushedText: () -> String,
        expectedSegments: () -> Int,
        options: APIConnectOptions,
        sleep: Sleep = RetryLoop.taskSleep,
        delay: Delay = RetryLoop.upstreamDelay,
        onError: ErrorHandler? = nil,
        attempt: (_ index: Int, _ progress: StreamAttempt) async throws -> Void
    ) async throws {
        for i in 0...options.maxRetry {
            let progress = StreamAttempt()
            do {
                try await attempt(i, progress)
                let text = pushedText()
                if !PyString.strip(text).isEmpty {
                    if progress.lastSegmentDuration <= 0.0 {
                        throw APIError("no audio frames were pushed for text: \(text)")
                    }
                    let expected = expectedSegments()
                    if expected != progress.numSegments {
                        throw APIError("number of segments mismatch: expected \(expected), but got \(progress.numSegments)")
                    }
                }
                return
            } catch let error as APIError {
                if error.statusCode == 499 { return }
                let pushed = progress.pushedDuration
                let shouldRetry = error.retryable && pushed == 0.0 && options.maxRetry > 0 && i < options.maxRetry
                if !shouldRetry {
                    // upstream logs "TTS failed after partial audio was already sent" when pushed > 0
                    onError?(error, false)
                    throw error
                }
                onError?(error, true)
                try await sleep(delay(error, options.intervalForRetry(i)))
            }
        }
    }
}
