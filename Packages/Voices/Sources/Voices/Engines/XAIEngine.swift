// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2025 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-xai/livekit/plugins/xai/tts.py (TTS, SynthesizeStream) and types.py
// (GrokVoices, TTSLanguages). The key check, the voice list and the choice of language from the book are ours.

import Foundation

/// xAI (Grok) voices over a WebSocket: words go out one by one as `text.delta`, base64 PCM comes back as
/// `audio.delta`, and `audio.done` ends a segment. Sockets are pooled and reused between segments.
public struct XAIEngine: CloudEngine, StreamingEngine {
    public static let websocketURL = "wss://api.x.ai/v1/tts"
    public static let sampleRate = 24000
    public static let defaultVoice = "ara"
    /// xAI's server ends a socket after about 2100 s; upstream rotates them before that.
    public static let maxSessionDuration = 1800.0
    /// Ours: the key check.
    public static let apiKeyURL = URL(string: "https://api.x.ai/v1/api-key")!
    /// `GrokVoices`.
    public static let voiceNames = ["carina", "zagan", "helix", "orion", "luna", "iris", "altair", "zenith", "perseus", "helios",
                                    "lux", "kepler", "rigel", "cosmo", "celeste", "ursa", "sirius", "lumen", "castor", "naksh",
                                    "atlas", "ara", "eve", "leo", "rex", "sal"]
    /// `TTSLanguages` without "auto".
    public static let languages = ["en", "ar-EG", "ar-SA", "ar-AE", "bn", "zh", "fr", "de", "hi", "id", "it", "ja", "ko",
                                   "pt-BR", "pt-PT", "ru", "es-MX", "es-ES", "tr", "vi"]

    public var kind: EngineKind { .xAI }
    /// `_MAX_INPUT_LEN["xai"]`.
    public var maxCharacters: Int { ProviderLimits.maxInputLength("xai") ?? 1000 }

    public var optimizeStreamingLatency: Int?
    public var speed: Double?
    public var textNormalization: Bool?
    /// The WebSocket transport for one-shot `synthesize`, which upstream also runs over the stream.
    public let ws: any WebSocketTransport
    public let pools: ProviderPools

    public init(optimizeStreamingLatency: Int? = nil, speed: Double? = nil, textNormalization: Bool? = nil,
                ws: any WebSocketTransport = URLSessionWebSocketTransport(), pools: ProviderPools = ProviderPools()) {
        self.optimizeStreamingLatency = optimizeStreamingLatency
        self.speed = speed
        self.textNormalization = textNormalization
        self.ws = ws
        self.pools = pools
    }

    // MARK: Ours: key check, voices, language

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        var request = URLRequest(url: Self.apiKeyURL)
        request.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        // a voice list only for a set-up service, as every engine
        _ = try ProviderPort.key(credentials)
        return Self.voiceNames.map { VoiceInfo(engine: .xAI, voiceID: $0, name: $0.capitalized, languages: Self.languages, detail: "Grok") }
    }

    /// The `language` parameter for a book's language: the listed tag, a listed tag of the same language, or
    /// "auto" (upstream's default).
    public static func language(for tag: String) -> String {
        let wanted = tag.replacingOccurrences(of: "_", with: "-").lowercased()
        if let exact = languages.first(where: { $0.lowercased() == wanted }) { return exact }
        let base = LanguageTag.base(tag)
        let preferred = ["ar": "ar-SA", "pt": "pt-BR", "es": "es-ES"]
        if let regional = preferred[base] { return regional }
        if languages.contains(base) { return base }
        return "auto"
    }

    // MARK: Port

    /// `_connect_ws`'s URL: `voice`, `language`, `codec`, `sample_rate`, then the options that were given.
    public func url(voice: String, language: String) -> URL {
        var params: [(String, PyURLEncode.Value)] = [
            ("voice", .string(voice)), ("language", .string(language)), ("codec", "pcm"), ("sample_rate", .int(Self.sampleRate)),
        ]
        if let optimizeStreamingLatency { params.append(("optimize_streaming_latency", .int(optimizeStreamingLatency))) }
        if let speed { params.append(("speed", .float(speed))) }
        // str(opts.text_normalization).lower()
        if let textNormalization { params.append(("text_normalization", .string(textNormalization ? "true" : "false"))) }
        return URL(string: "\(Self.websocketURL)?\(PyURLEncode.urlencode(params))")!
    }

    /// The pool for a voice: sockets carry the voice and language in their address.
    func pool(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) throws -> ConnectionPool<PooledSocket> {
        let key = try ProviderPort.key(credentials)
        let url = url(voice: voice.voiceID.isEmpty ? Self.defaultVoice : voice.voiceID, language: Self.language(for: language))
        return pools.pool(url.absoluteString + ProviderPools.hash(key)) {
            ConnectionPool<PooledSocket>(maxSessionDuration: Self.maxSessionDuration, markRefreshedOnGet: false,
                                         connect: { timeout in try await Self.connect(url: url, key: key, timeout: timeout, ws: ws) },
                                         close: { socket in await socket.connection.close() })
        }
    }

    /// `_connect_ws`.
    static func connect(url: URL, key: String, timeout: Double, ws: any WebSocketTransport) async throws -> PooledSocket {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            return PooledSocket(try await ws.connect(request))
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.connection("failed to connect to xAI") }
            // the request headers carry the key, so the handshake error is not chained (#6739)
            if let failure = ProviderPort.handshakeFailure(error) {
                var status = APIError.status(failure.message, statusCode: failure.status, requestID: nil, body: nil)
                status.cause = failure.engineError
                throw status
            }
            throw APIError.connection("failed to connect to xAI (\(String(describing: type(of: error))))")
        }
    }

    /// `json.dumps({"type": "text.delta", "delta": word})` for each word of the segment, then `text.done`.
    /// The words are `basic.WordTokenizer(ignore_punctuation=False)`'s stream, sent without spaces as upstream.
    public static func messages(for text: String) -> [String] {
        var stream = BasicWordTokenizer(ignorePunctuation: false).stream()
        _ = try? stream.push(text)
        _ = try? stream.endInput()
        return stream.events.map { PyJSON.object([("type", "text.delta"), ("delta", .string($0.token))]).encoded(.python) }
            + [PyJSON.object([("type", "text.done")]).encoded(.python)]
    }

    /// `_run_ws` inside `_run`'s error handling: one segment over a pooled socket. Every failure but a timeout
    /// becomes `APIConnectionError()` with the failure as its cause, as upstream's last `except Exception`.
    static func run(_ text: String, pool: ConnectionPool<PooledSocket>, timeout: Double,
                    audio: @escaping @Sendable (Data) -> Void) async throws {
        do {
            try await pool.withConnection(timeout: timeout) { socket in
                try await runWS(text, connection: socket.connection, timeout: timeout, audio: audio)
            }
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection(cause: error)
        }
    }

    /// `_run_ws`: the send and receive tasks together.
    static func runWS(_ text: String, connection: any WebSocketConnection,
                      timeout: Double = APIConnectOptions.default.timeout,
                      audio: @escaping @Sendable (Data) -> Void) async throws {
        let inputEnded = LockedValue(false)
        let frames = messages(for: text)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for (index, frame) in frames.enumerated() {
                    // upstream sets `input_ended` once `text.done` is sent, before its receive task runs again;
                    // the tasks here run in parallel, so it is set just before, or a quick `audio.done` is missed
                    if index == frames.count - 1 { inputEnded.withLock { $0 = true } }
                    try await connection.send(text: frame)
                }
            }
            group.addTask {
                while true {
                    let message: WebSocketMessage
                    do {
                        message = try await connection.receive(timeout: timeout)
                    } catch let closed as WebSocketClosed {
                        throw APIError.status("xAI connection closed unexpectedly", statusCode: closed.code == 0 ? -1 : closed.code,
                                              body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                    }
                    // upstream logs "Unexpected xAI message type" and goes on
                    guard case .text(let payload) = message else { continue }
                    let data = try ProviderPort.jsonLoads(payload)
                    switch data["type"]?.string {
                    case "audio.delta":
                        guard let delta = data["delta"]?.string else { throw APIError("KeyError: 'delta'") }
                        audio(try ProviderPort.b64decode(delta))
                    case "audio.done":
                        if inputEnded.current { return }
                    case "error":
                        throw APIError.status(data["message"]?.string ?? "unknown xAI error", statusCode: -1,
                                              body: ProviderPort.pyRepr(data))
                    default:
                        // upstream logs "Unexpected xAI message"
                        continue
                    }
                }
            }
            defer { group.cancelAll() }
            try await group.waitForAll()
        }
    }

    // MARK: CloudEngine

    /// `synthesize` is `_synthesize_with_stream` upstream: one segment over the same pooled socket.
    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let pool = try pool(voice: request.voice, language: request.language, credentials: credentials, ws: ws)
        let pcm = LockedValue(Data())
        try await Self.run(request.text, pool: pool, timeout: APIConnectOptions.default.timeout) { piece in
            pcm.withLock { $0.append(piece) }
        }
        let audio = pcm.current
        if audio.isEmpty { throw ProviderPort.noAudio(request.text) }
        return ClipBridge.clip(pcm: audio, sampleRate: Self.sampleRate, text: request.text)
    }

    // MARK: StreamingEngine

    /// `TTSCapabilities(streaming=True)`.
    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let pool = try pool(voice: voice, language: language, credentials: credentials, ws: ws)
        await pool.prewarm()
        let timeout = options.timeout
        return ProviderStreamSession(sampleRate: Self.sampleRate, options: options) { segment, audio in
            try await Self.run(segment.text, pool: pool, timeout: timeout, audio: audio)
            return []
        }
    }

    /// Prewarms the pools already made for this key; `prewarm(voice:language:...)` makes one for a voice.
    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.closeAll() }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? ProviderPort.key(credentials) else { return }
        for pool in pools.pools(matching: ProviderPools.hash(key)) { await pool.prewarm() }
    }

    public func prewarm(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) async {
        guard let pool = try? pool(voice: voice, language: language, credentials: credentials, ws: ws) else { return }
        await pool.prewarm()
    }
}
