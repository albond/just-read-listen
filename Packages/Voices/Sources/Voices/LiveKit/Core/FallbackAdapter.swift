// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tts/fallback_adapter.py (FallbackAdapter, FallbackChunkedStream).

import Foundation

/// `FallbackAdapter`: an ordered list of voices; a request goes to the first available one, and a failure
/// marks it unavailable, tries the next, and starts a recovery probe that marks it available again once it
/// answers.
///
/// Only the chunked path (`FallbackChunkedStream`) is ported: book segments are whole sentences, so each one is
/// a chunked request. Not ported: resampling (each member's clip is a whole file the player opens as it is),
/// the `fallback_activated` forwarding and its `serving` count, telemetry. The partial-audio rule ("already
/// synthesized audio, ignoring fallback") cannot occur, since a member gives a whole clip or fails.
public actor FallbackAdapter {
    /// One voice in the chain and how to make a clip with it.
    public struct Member: Sendable {
        public var label: String
        public var voice: VoiceInfo
        /// One synthesis with the given options. The adapter wraps it in the retry loop.
        public var synthesize: @Sendable (SynthesisRequest, APIConnectOptions) async throws -> SpeechClip

        public init(label: String, voice: VoiceInfo, synthesize: @escaping @Sendable (SynthesisRequest, APIConnectOptions) async throws -> SpeechClip) {
            self.label = label
            self.voice = voice
            self.synthesize = synthesize
        }

        /// A cloud engine with one of its voices.
        public init(engine: any CloudEngine, voice: VoiceInfo, credentials: Credentials, transport: any HTTPTransport) {
            self.init(label: engine.kind.rawValue, voice: voice) { request, _ in
                try await engine.synthesize(request, credentials: credentials, transport: transport)
            }
        }
    }

    /// `AvailabilityChangedEvent`.
    public struct AvailabilityChanged: Sendable, Hashable {
        public var index: Int
        public var label: String
        public var available: Bool
    }

    public struct InvalidValue: Error, Sendable, CustomStringConvertible {
        public let description: String
    }

    private struct Status {
        var available = true
        var recovering: Task<Void, Never>?
    }

    public let members: [Member]
    public let maxRetryPerTTS: Int
    private var status: [Status]
    private var closed = false
    private let sleep: RetryLoop.Sleep
    private let delay: RetryLoop.Delay
    /// The member that served the last request.
    public private(set) var activeIndex = 0

    public nonisolated let availabilityChanges: AsyncStream<AvailabilityChanged>
    private let availabilityContinuation: AsyncStream<AvailabilityChanged>.Continuation

    public init(_ members: [Member], maxRetryPerTTS: Int = 2, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                delay: @escaping RetryLoop.Delay = ClipBridge.honouringRetryAfter) throws(InvalidValue) {
        if members.count < 1 { throw InvalidValue(description: "at least one TTS instance must be provided.") }
        self.members = members
        self.maxRetryPerTTS = maxRetryPerTTS
        self.status = members.map { _ in Status() }
        self.sleep = sleep
        self.delay = delay
        (availabilityChanges, availabilityContinuation) = AsyncStream<AvailabilityChanged>.makeStream()
    }

    /// `_next_instance`: the first available member, or the first one when all are down.
    public func nextIndex() -> Int {
        status.firstIndex { $0.available } ?? 0
    }

    public func isAvailable(_ index: Int) -> Bool { status[index].available }

    /// `synthesize(text, conn_options=DEFAULT_FALLBACK_API_CONNECT_OPTIONS)`: the clip and the member that made it.
    public func synthesize(_ request: SynthesisRequest, options: APIConnectOptions = .fallback) async throws -> (clip: SpeechClip, index: Int) {
        var served = 0
        let clip = try await ClipBridge.synthesize(text: request.text, options: options, sleep: sleep, delay: delay) {
            let (clip, index) = try await self.run(request, options: options)
            served = index
            return clip
        }
        return (clip, served)
    }

    /// `FallbackChunkedStream._run`.
    private func run(_ request: SynthesisRequest, options: APIConnectOptions) async throws -> (SpeechClip, Int) {
        let startTime = Date().timeIntervalSince1970
        // when every member is down, all are tried again, the first one first
        let allFailed = status.allSatisfy { !$0.available }

        for (i, member) in members.enumerated() {
            if status[i].available || allFailed {
                do {
                    let clip = try await trySynthesize(member, request, options: options)
                    activeIndex = i
                    return (clip, i)
                } catch {
                    if status[i].available {
                        status[i].available = false
                        availabilityContinuation.yield(AvailabilityChanged(index: i, label: member.label, available: false))
                    }
                }
            }
            tryRecovery(i, request, options: options)
        }
        let elapsed = Date().timeIntervalSince1970 - startTime
        throw APIError.connection("all TTSs failed (\(PyString.repr(members.map(\.label)))) after \(PyString.repr(elapsed)) seconds")
    }

    /// `_try_synthesize`: the member's own retry loop, `max_retry_per_tts` retries with the caller's timeout and
    /// interval.
    private func trySynthesize(_ member: Member, _ request: SynthesisRequest, options: APIConnectOptions) async throws -> SpeechClip {
        let childOptions = try options.replacing(maxRetry: maxRetryPerTTS, retryInterval: options.retryInterval, timeout: options.timeout)
        var spoken = request
        spoken.voice = member.voice
        return try await ClipBridge.synthesize(text: spoken.text, options: childOptions, sleep: sleep, delay: delay) {
            try await member.synthesize(spoken, childOptions)
        }
    }

    /// `_try_recovery`: a probe with the same text, unless one is already running or the adapter is closed.
    private func tryRecovery(_ index: Int, _ request: SynthesisRequest, options: APIConnectOptions) {
        guard !closed else { return }
        if let running = status[index].recovering, !recoveryDone[index, default: true] {
            _ = running
            return
        }
        recoveryDone[index] = false
        let member = members[index]
        status[index].recovering = Task {
            defer { self.recoveryDone[index] = true }
            do {
                _ = try await self.trySynthesize(member, request, options: options)
                guard !Task.isCancelled else { return }
                self.status[index].available = true
                self.availabilityContinuation.yield(AvailabilityChanged(index: index, label: member.label, available: true))
            } catch {
                // the failure was already reported by the request that started the probe
            }
        }
    }

    private var recoveryDone: [Int: Bool] = [:]

    /// Waits for every recovery probe in flight. For tests.
    func waitForRecoveries() async {
        for s in status { await s.recovering?.value }
    }

    /// `aclose()`: no new probes, and the running ones are cancelled.
    public func close() async {
        closed = true
        for s in status {
            s.recovering?.cancel()
            await s.recovering?.value
        }
        availabilityContinuation.finish()
    }

    /// A session that speaks each segment through the chain. The `spokenBy` event names the voice used when it
    /// is not the segment's own.
    public nonisolated func session(options: APIConnectOptions = .fallback, lookup: SegmentSession.Lookup? = nil,
                                    store: SegmentSession.Store? = nil) -> SegmentSession {
        SegmentSession(synthesize: { request in
            let (clip, index) = try await self.synthesize(request, options: options)
            return SegmentResult(clip: clip, voice: self.members[index].voice)
        }, lookup: lookup, store: store)
    }
}
