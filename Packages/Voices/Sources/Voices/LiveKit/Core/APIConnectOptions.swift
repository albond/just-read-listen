// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/types.py (APIConnectOptions, DEFAULT_API_CONNECT_OPTIONS),
// tts/stream_adapter.py and tts/fallback_adapter.py (their default options).

import Foundation

/// `APIConnectOptions`: how many times to retry, how long to wait between tries, and the timeouts.
public struct APIConnectOptions: Sendable, Hashable {
    /// Retries after the first try.
    public let maxRetry: Int
    /// Seconds between retries (the first retry waits 0.1 s).
    public let retryInterval: Double
    /// Seconds to connect to the service.
    public let timeout: Double
    /// Seconds without anything arriving on a live connection before it counts as failed.
    public let livenessTimeout: Double

    public struct InvalidValue: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `__post_init__` checks the values the same way and with the same messages.
    public init(maxRetry: Int = 3, retryInterval: Double = 2.0, timeout: Double = 10.0, livenessTimeout: Double = 6.0) throws(InvalidValue) {
        if maxRetry < 0 { throw InvalidValue(description: "max_retry must be greater than or equal to 0") }
        if retryInterval < 0 { throw InvalidValue(description: "retry_interval must be greater than or equal to 0") }
        if timeout < 0 { throw InvalidValue(description: "timeout must be greater than or equal to 0") }
        if !livenessTimeout.isFinite || livenessTimeout <= 0 {
            throw InvalidValue(description: "liveness_timeout must be a finite number greater than 0")
        }
        self.maxRetry = maxRetry
        self.retryInterval = retryInterval
        self.timeout = timeout
        self.livenessTimeout = livenessTimeout
    }

    /// `_interval_for_retry(num_retries)`: the first retry is almost at once, then `retry_interval`.
    public func intervalForRetry(_ numRetries: Int) -> Double {
        if numRetries == 0 { return 0.1 }
        return retryInterval
    }

    /// `dataclasses.replace(options, ...)`, which runs the same checks.
    public func replacing(maxRetry: Int? = nil, retryInterval: Double? = nil, timeout: Double? = nil,
                          livenessTimeout: Double? = nil) throws(InvalidValue) -> APIConnectOptions {
        try APIConnectOptions(maxRetry: maxRetry ?? self.maxRetry, retryInterval: retryInterval ?? self.retryInterval,
                              timeout: timeout ?? self.timeout, livenessTimeout: livenessTimeout ?? self.livenessTimeout)
    }

    /// `DEFAULT_API_CONNECT_OPTIONS`.
    public static let `default` = try! APIConnectOptions()
    /// `DEFAULT_STREAM_ADAPTER_API_CONNECT_OPTIONS`: no retry in the adapter, the wrapped synthesis retries.
    public static let streamAdapter = try! APIConnectOptions(maxRetry: 0, timeout: APIConnectOptions.default.timeout)
    /// `DEFAULT_FALLBACK_API_CONNECT_OPTIONS`: no retry around the fallback adapter.
    public static let fallback = try! APIConnectOptions(maxRetry: 0, timeout: APIConnectOptions.default.timeout)
}
