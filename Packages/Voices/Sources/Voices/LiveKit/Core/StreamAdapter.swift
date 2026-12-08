// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/tts/stream_adapter.py (StreamAdapter, StreamAdapterWrapper).

import Foundation

/// What one segment's synthesis gave: the clip and the voice that spoke it.
public struct SegmentResult: Sendable {
    public var clip: SpeechClip
    public var voice: VoiceInfo

    public init(clip: SpeechClip, voice: VoiceInfo) {
        self.clip = clip
        self.voice = voice
    }
}

/// `StreamAdapterWrapper`: a streamed session over a synthesis that makes whole clips, one per segment.
///
/// Upstream cuts the incoming text into sentences with its own tokenizer; here each pushed segment already is
/// a sentence from the book, so it is the token. Each segment's transcript is pushed before it is spoken (with
/// a start of 0 from the segment's start, where upstream counts from the stream's start), blank segments are
/// skipped after that, and the wrapped synthesis runs with the caller's options while the adapter itself does
/// not retry (`APIConnectOptions.streamAdapter`). A failed segment ends the session with its error.
///
/// Not upstream: a finished blank segment still gives an empty `finished` event so a player waiting on it moves
/// on, the optional cache hooks, `maxInFlight` (upstream makes one sentence at a time, which is the default; the
/// reader asks for more, so the next sentence is made while one plays, its events still in order) and dropping
/// a segment not begun yet with `cancel(segmentID:)`.
public final class SegmentSession: SpeechSession, Sendable {
    public typealias Synthesize = @Sendable (SynthesisRequest) async throws -> SegmentResult
    /// Our addition: a clip already made for the request, so it is not sent again.
    public typealias Lookup = @Sendable (SynthesisRequest) async -> SpeechClip?
    /// Our addition: keeps a finished clip under the request that the voice actually spoke.
    public typealias Store = @Sendable (SynthesisRequest, SpeechClip) async -> Void

    private let session: StreamedSegmentSession

    public init(synthesize: @escaping Synthesize, lookup: Lookup? = nil, store: Store? = nil, maxInFlight: Int = 1) {
        session = StreamedSegmentSession(maxInFlight: maxInFlight) { segment, emit in
            try await Self.run(segment, synthesize: synthesize, lookup: lookup, store: store, emit: emit)
        }
    }

    public var events: AsyncThrowingStream<SpeechEvent, Error> { session.events }

    private static func run(_ segment: TextSegment, synthesize: Synthesize, lookup: Lookup?, store: Store?,
                            emit: @Sendable (SpeechEvent) -> Void) async throws {
        try Task.checkCancellation()
        emit(.started(segmentID: segment.id))
        emit(.words(segmentID: segment.id, [TimedString(text: segment.text, startTime: 0)]))
        guard !PyString.strip(segment.text).isEmpty else {
            emit(.finished(segmentID: segment.id, SpeechClip(audio: Data(), format: "wav")))
            return
        }
        if let lookup, let cached = await lookup(segment.request) {
            emit(.audio(segmentID: segment.id, cached.audio, ClipBridge.encoding(of: cached)))
            emit(.finished(segmentID: segment.id, cached))
            return
        }
        let result = try await synthesize(segment.request)
        if result.voice != segment.request.voice {
            emit(.spokenBy(segmentID: segment.id, result.voice))
        }
        emit(.audio(segmentID: segment.id, result.clip.audio, ClipBridge.encoding(of: result.clip)))
        if let store, !result.clip.audio.isEmpty {
            var spoken = segment.request
            spoken.voice = result.voice
            await store(spoken, result.clip)
        }
        emit(.finished(segmentID: segment.id, result.clip))
    }

    public func push(_ segment: TextSegment) async throws { try await session.push(segment) }

    /// Each segment is already whole, so there is nothing held back to flush.
    public func flush() async throws { try await session.flush() }

    public func endInput() async throws { try await session.endInput() }

    public func cancel(segmentID: String) async -> Bool { await session.cancel(segmentID: segmentID) }

    public func close() async { await session.close() }
}

/// `StreamAdapter`: a non-streaming cloud engine used as a streaming one. Every existing engine works this way.
public struct ChunkedStreamingEngine: StreamingEngine {
    public let engine: any CloudEngine
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    /// Ours: sentences made at once. Upstream makes one at a time, the default; the app's registry asks for a
    /// few, as the reader keeps a few ahead.
    public var maxInFlight: Int

    public init(_ engine: any CloudEngine, lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep, maxInFlight: Int = 1) {
        self.engine = engine
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
        self.maxInFlight = maxInFlight
    }

    public var kind: EngineKind { engine.kind }

    /// `TTSCapabilities(streaming=True, aligned_transcript=True)` upstream; here streaming is false, since
    /// nothing is said before the whole clip is made, and the times are the voice's own.
    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: false, alignedTranscript: voice.timings)
    }

    /// `options` are the wrapped synthesis's (upstream's `conn_options` passed to `stream()`).
    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let engine = self.engine, sleep = self.sleep
        return SegmentSession(synthesize: { request in
            let clip = try await ClipBridge.synthesize(engine, request, credentials: credentials, transport: http,
                                                       options: options, sleep: sleep)
            return SegmentResult(clip: clip, voice: request.voice)
        }, lookup: lookup, store: store, maxInFlight: maxInFlight)
    }
}
