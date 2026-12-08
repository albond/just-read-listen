// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/inference/tts.py and inference/_utils.py.
// Not ported: the expressive markup lowering (`normalize_markup`, `convert_markup`, `drop_bracket_cues`), so text
// that carries LiveKit's markup tags (`<expression …/>`, `<break …/>`) is sent as it is; plain book text is sent
// as upstream sends it. The reader task that answers a gateway handoff while a socket sits idle is not ported
// either: a handoff seen during a run retires the socket after the run. The model list, the book's timestamp
// requests, the key check and the mapping to our errors are ours.

import Foundation
import Synchronization

/// A fallback model the gateway tries when the primary fails (`FallbackModel`).
public struct LiveKitFallbackModel: Sendable, Hashable {
    public var model: String
    /// An empty string selects the model's default voice.
    public var voice: String
    /// Upstream's `extra_kwargs`: absent (nil) or a dict.
    public var extraKwargs: PyJSON?

    public init(model: String, voice: String, extraKwargs: PyJSON? = nil) {
        self.model = model
        self.voice = voice
        self.extraKwargs = extraKwargs
    }

    /// `_normalize_fallback`'s `_make_fallback` for a "provider/model[:voice]" string.
    public init(_ string: String) {
        let (model, voice) = LiveKitInference.parseModelString(string)
        self.init(model: model, voice: voice.flatMap { $0.isEmpty ? nil : $0 } ?? "")
    }
}

/// `FallbackActivatedEvent`: a fallback model produced the audio.
public struct LiveKitFallbackActivated: Sendable, Hashable {
    public var sessionID: String
    public var fallbackType: String
    public var provider: String
    public var model: String
    public var voice: String
    public var cause: String
}

public enum LiveKitInference {
    public static let defaultURL = "https://agent-gateway.livekit.cloud/v1"
    public static let stagingURL = "https://agent-gateway.staging.livekit.cloud/v1"
    public static let defaultEncoding = "pcm_s16le"
    public static let defaultSampleRate = 24000

    public static let headerUserAgent = "User-Agent"
    public static let headerRequestID = "X-LiveKit-Request-Id"
    public static let headerSessionID = "X-LiveKit-Session-ID"

    /// `TTSModels`: every literal of `CartesiaModels` … `AssemblyAIModels`, in order.
    public static let models = [
        "cartesia", "cartesia/sonic-3.5", "cartesia/sonic-3", "cartesia/sonic-2", "cartesia/sonic-turbo", "cartesia/sonic",
        "cartesia/sonic-3-latest", "cartesia/sonic-latest",
        "deepgram", "deepgram/aura", "deepgram/aura-2",
        "rime", "rime/coda", "rime/mistv2", "rime/mistv3", "rime/mist",
        "inworld", "inworld/inworld-tts-2", "inworld/inworld-tts-2-flash", "inworld/inworld-tts-1.5-max",
        "inworld/inworld-tts-1.5-mini", "inworld/inworld-tts-1.5", "inworld/inworld-tts-1-max", "inworld/inworld-tts-1",
        "xai/tts-1",
        "fishaudio", "fishaudio/s2.1-pro", "fishaudio/s2.1-pro-free", "fishaudio/s2-pro", "fishaudio/drama-3",
        "assemblyai", "assemblyai/assemblyai-tts-1",
    ]

    static let fallbackTypes: Set<String> = ["unknown", "fallback", "system_default"]
    static let fallbackCauses: Set<String> = ["unknown", "timeout", "provider_error", "quota_exceeded"]

    /// `_parse_model_string`: the part after the last ":" is the voice; an empty one still counts.
    public static func parseModelString(_ model: String) -> (String, String?) {
        guard let index = model.lastIndex(of: ":") else { return (model, nil) }
        return (String(model[..<index]), String(model[model.index(after: index)...]))
    }

    /// `_has_aligned_transcript(model, extra_kwargs)`.
    public static func hasAlignedTranscript(model: String, extraKwargs: PyJSON) -> Bool {
        let provider = String(model.split(separator: "/", omittingEmptySubsequences: false).first ?? "")
        switch provider {
        case "cartesia": return extraKwargs["add_timestamps"]?.pyTruthy ?? false
        case "inworld": return ["WORD", "CHARACTER"].contains(extraKwargs["timestamp_type"]?.string ?? "")
        case "assemblyai": return extraKwargs["word_timestamps"] != .bool(false)
        default: return false
        }
    }

    /// `_terminal_denial(headers)`.
    public static func terminalDenial(_ headers: [String: String]) -> Bool {
        PyString.strip(headers["x-should-retry"] ?? "").lowercased() == "false"
    }

    /// `create_api_error_from_response(error)` for a refused handshake. `headers` have lowercased names.
    public static func apiErrorFromResponse(status: Int, message: String = "Invalid response status",
                                            headers: [String: String]) -> APIError {
        let quota = headers["x-livekit-inference-quota-message"].flatMap { $0.isEmpty ? nil : $0 } ?? message
        let category = headers["x-livekit-inference-quota-category"].flatMap { $0.isEmpty ? nil : $0 }
        var result = APIError.fromHTTP(quota, status: status, requestID: headers[headerRequestID.lowercased()],
                                       body: category.map { PyCompat.repr(.object([("category", .string($0))])) })
        if terminalDenial(headers) { result.retryable = false }
        return result
    }

    /// `get_inference_headers()` outside a job: only the user agent. Ours unless `ProviderIdentity.upstream`;
    /// the upstream value carries the Python version, which cannot be known here, so it reads "3".
    public static var inferenceHeaders: [(String, String)] {
        let agent = ProviderIdentity.current == .upstream
            ? "LiveKit Agents/\(ProviderIdentity.upstreamPluginVersion) (python 3)" : ProviderIdentity.appName
        return [(headerUserAgent, agent)]
    }

    /// `create_inference_request_id(session_id, "tts")`.
    public static func requestID(sessionID: String?) -> String {
        LiveKitTokenizer.shortUUID(sessionID.map { "\($0)_tts_" } ?? "")
    }
}

/// The options of the gateway's TTS (`_TTSOptions`).
public struct LiveKitInferenceOptions: Sendable, Hashable {
    public var model: String
    public var voice: String?
    public var language: LiveKitLanguageCode?
    public var encoding: String = LiveKitInference.defaultEncoding
    public var sampleRate: Int = LiveKitInference.defaultSampleRate
    public var baseURL: String = LiveKitInference.defaultURL
    public var extraKwargs: PyJSON = .object([])
    /// nil is upstream's `NOT_GIVEN`.
    public var fallback: [LiveKitFallbackModel]?
    public var disableSystemDefaultFallback = false
    public var connectOptions: APIConnectOptions = .default

    /// `TTS.__init__`: a voice after ":" in the model is used unless a voice is given.
    public init(model: String, voice: String? = nil, language: String? = nil, extraKwargs: PyJSON = .object([]),
                fallback: [LiveKitFallbackModel]? = nil, disableSystemDefaultFallback: Bool = false,
                baseURL: String = LiveKitInference.defaultURL, connectOptions: APIConnectOptions = .default) {
        let (parsedModel, parsedVoice) = LiveKitInference.parseModelString(model)
        self.model = parsedModel
        self.voice = voice ?? parsedVoice
        self.language = language.map(LiveKitLanguageCode.init)
        self.extraKwargs = extraKwargs
        self.fallback = fallback
        self.disableSystemDefaultFallback = disableSystemDefaultFallback
        self.baseURL = baseURL
        self.connectOptions = connectOptions
    }

    public var provider: String { String(model.split(separator: "/", omittingEmptySubsequences: false).first ?? "") }

    /// `_build_session_create_payload(opts)`.
    public func sessionCreatePayload() -> PyJSON {
        var params: [(String, PyJSON)] = [
            ("type", "session.create"),
            ("sample_rate", .string(String(sampleRate))),
            ("encoding", .string(encoding)),
            ("extra", extraKwargs),
        ]
        if let voice, !voice.isEmpty { params.append(("voice", .string(voice))) }
        if !model.isEmpty { params.append(("model", .string(model))) }
        if let language, !language.code.isEmpty { params.append(("language", .string(language.code))) }
        if (fallback.map { !$0.isEmpty } ?? false) || disableSystemDefaultFallback {
            let models: [PyJSON] = (fallback ?? []).map { item in
                .object([("model", .string(item.model)), ("voice", .string(item.voice)), ("extra", item.extraKwargs ?? .object([]))])
            }
            var fallbackObject: [(String, PyJSON)] = [("models", .array(models))]
            if disableSystemDefaultFallback { fallbackObject.append(("disable_system_default_fallback", true)) }
            params.append(("fallback", .object(fallbackObject)))
        }
        params.append(("connection", .object([
            ("timeout", .float(connectOptions.timeout)),
            ("retries", .int(connectOptions.maxRetry)),
        ])))
        params.append(("handoff_protocol", 1))
        return .object(params)
    }

    /// The address `_connect_ws` dials: "http" becomes "ws" once, then `/tts?model=…`.
    public var socketURL: String {
        var base = baseURL
        if base.hasPrefix("http://") || base.hasPrefix("https://"), let range = base.range(of: "http") {
            base = base.replacingCharacters(in: range, with: "ws")
        }
        return "\(base)/tts?\(PyURLEncode.urlencode([("model", .string(model))]))"
    }

    /// One `input_transcript` packet of `_send_text_task`.
    public func inputTranscript(_ token: String) -> String {
        var generation: [(String, PyJSON)] = []
        if let voice, !voice.isEmpty { generation.append(("voice", .string(voice))) }
        if !model.isEmpty { generation.append(("model", .string(model))) }
        if let language, !language.code.isEmpty { generation.append(("language", .string(language.code))) }
        let extra: PyJSON = extraKwargs.pyTruthy ? extraKwargs : .object([])
        return PyJSON.object([
            ("type", "input_transcript"),
            ("transcript", .string(token + " ")),
            ("generation_config", .object(generation)),
            ("extra", extra),
        ]).encoded()
    }

    public static let sessionFlush = PyJSON.object([("type", "session.flush")]).encoded()

    /// `sentence_tokenizer(provider, expressive=False)`: the provider's cap, no batching.
    public var sentenceTokenizer: BlingfireSentenceTokenizer {
        ProviderLimits.sentenceTokenizer(provider: provider, expressive: false)
    }
}

/// One pooled gateway connection (`_TTSConnection`): the socket and the gateway's handoff request, if any.
public final class LiveKitInferenceConnection: Sendable {
    public let socket: any WebSocketConnection
    public let sessionID: String?
    let handoffID = Mutex<String?>(nil)

    init(socket: any WebSocketConnection, sessionID: String?) {
        self.socket = socket
        self.sessionID = sessionID
    }
}

/// LiveKit Inference: one gateway to several providers' voices, with the user's own LiveKit Cloud key (in
/// `keyID`) and secret (in `key`); `address` may name another gateway. Audio is 24 kHz PCM; Cartesia and Inworld
/// voices give word times.
public struct LiveKitInferenceEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .liveKit }
    /// Ours: one book sentence per request.
    public var maxCharacters: Int { 1000 }

    /// The socket transport `synthesize` uses, as upstream's `synthesize` runs a stream.
    public var ws: any WebSocketTransport
    public var pools: SocketPools

    public init(ws: any WebSocketTransport = URLSessionWebSocketTransport(), pools: SocketPools = .shared) {
        self.ws = ws
        self.pools = pools
    }

    /// The voice's options: its id is a model string ("cartesia/sonic-3" or "cartesia/sonic-3:voice").
    func options(for voice: VoiceInfo, language: String, credentials: Credentials, connect: APIConnectOptions) -> LiveKitInferenceOptions {
        let address = credentials.address.trimmingCharacters(in: .whitespacesAndNewlines)
        var opts = LiveKitInferenceOptions(model: voice.voiceID.isEmpty ? "cartesia/sonic-3" : voice.voiceID,
                                           language: language.isEmpty ? nil : language,
                                           baseURL: address.isEmpty ? LiveKitInference.defaultURL : address,
                                           connectOptions: connect)
        opts.extraKwargs = Self.bookExtra(for: opts.model)
        return opts
    }

    /// Ours: ask for word times where the provider gives them.
    public static func bookExtra(for model: String) -> PyJSON {
        switch String(model.split(separator: "/", omittingEmptySubsequences: false).first ?? "") {
        case "cartesia": .object([("add_timestamps", true)])
        case "inworld": .object([("timestamp_type", "WORD")])
        default: .object([])
        }
    }

    static func secrets(_ credentials: Credentials) throws -> (String, String) {
        let key = credentials.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !secret.isEmpty else { throw EngineError.notConfigured }
        return (key, secret)
    }

    /// `_connect_ws`'s handshake request.
    public static func socketRequest(options: LiveKitInferenceOptions, apiKey: String, apiSecret: String, now: Date = Date()) throws -> URLRequest {
        guard let url = URL(string: options.socketURL) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        for (name, value) in LiveKitInference.inferenceHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let token = try LiveKitAccessToken.create(apiKey: apiKey, apiSecret: apiSecret, now: now)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// `_connect_ws`: the handshake, then `session.create`.
    public static func connect(options: LiveKitInferenceOptions, apiKey: String, apiSecret: String, ws: any WebSocketTransport,
                               timeout: Double) async throws -> LiveKitInferenceConnection {
        var request = try socketRequest(options: options, apiKey: apiKey, apiSecret: apiSecret)
        request.timeoutInterval = timeout
        let socket: any WebSocketConnection
        do {
            socket = try await ws.connect(request)
        } catch let error as APIError {
            if let status = error.statusCode {
                var headers: [String: String] = [:]
                if case .status(_, let requestID) = error.kind, let requestID { headers[LiveKitInference.headerRequestID.lowercased()] = requestID }
                throw LiveKitInference.apiErrorFromResponse(status: status, headers: headers)
            }
            if error.kind == .timeout { throw APIError.timeout("LiveKit Inference TTS connection timed out.", cause: error) }
            throw APIError.connection("failed to connect to LiveKit Inference TTS", cause: error)
        }
        do {
            try await socket.send(text: options.sessionCreatePayload().encoded())
        } catch {
            await socket.close()
            throw APIError.connection("failed to send session.create message to LiveKit Inference TTS", cause: error)
        }
        // outside a job the SDK sets no session id header
        return LiveKitInferenceConnection(socket: socket, sessionID: nil)
    }

    /// What one run gave.
    public struct RunResult: Sendable {
        public var audio = SegmentAudio()
        public var fallback: LiveKitFallbackActivated?
    }

    /// `fallback_activated` as upstream validates it: every field a string; unknown types and causes become
    /// "unknown"; an invalid notice is ignored.
    public static func fallbackEvent(_ data: PyJSON) -> LiveKitFallbackActivated? {
        guard let type = data["fallback_type"]?.string, let cause = data["cause"]?.string,
              let session = data["session_id"]?.string, let provider = data["provider"]?.string,
              let model = data["model"]?.string, let voice = data["voice"]?.string else { return nil }
        return LiveKitFallbackActivated(sessionID: session,
                                        fallbackType: LiveKitInference.fallbackTypes.contains(type) ? type : "unknown",
                                        provider: provider, model: model, voice: voice,
                                        cause: LiveKitInference.fallbackCauses.contains(cause) ? cause : "unknown")
    }

    /// One run of `SynthesizeStream._run` on a connection: the sentences, `session.flush`, then events until
    /// `done`. Errors as upstream's `_run` maps them.
    public static func run(text: String, options: LiveKitInferenceOptions, connection: LiveKitInferenceConnection,
                           connectOptions: APIConnectOptions, progress: RetryLoop.StreamAttempt) async throws -> RunResult {
        var result = RunResult()
        let requestID = LiveKitInference.requestID(sessionID: connection.sessionID)
        let socket = connection.socket
        let provider = options.provider
        do {
            for token in ProviderSessions.tokens(options.sentenceTokenizer, text) {
                try await socket.send(text: options.inputTranscript(token))
            }
            try await socket.send(text: LiveKitInferenceOptions.sessionFlush)
            while true {
                let message: WebSocketMessage
                do {
                    message = try await ProviderTimeout.run(.seconds(connectOptions.timeout)) { try await socket.receive() }
                } catch is ProviderTimeout {
                    throw APIError.timeout()
                } catch is WebSocketClosed {
                    throw APIError.status("Gateway connection closed unexpectedly", requestID: requestID)
                } catch let error as APIError where error.isConnectionError {
                    throw APIError.connection("Gateway connection lost", cause: error)
                }
                guard let textMessage = ProviderSessions.text(message) else { continue }
                let data = (try? PyCompat.loads(textMessage)) ?? .object([])
                switch data["type"]?.string {
                case "session.handoff.request":
                    // the reader task takes this one out of the stream upstream
                    connection.handoffID.withLock { $0 = data["handoff_id"].map { $0.string ?? PyCompat.repr($0) } ?? "None" }
                case "fallback_activated":
                    if let event = fallbackEvent(data) { result.fallback = event }
                case "output_audio":
                    guard let audio = data["audio"]?.string else { throw EngineError.badResponse("'audio'") }
                    result.audio.push(try PyCompat.b64decode(audio), progress: progress, bytesPerSecond: Double(options.sampleRate * 2))
                case "output_alignment":
                    if let words = data["words"]?.arrayValue, !words.isEmpty {
                        for word in words {
                            guard let text = word["word"]?.string else { throw EngineError.badResponse("'word'") }
                            result.audio.words.append(TimedString(text: provider == "cartesia" ? "\(text) " : text,
                                                                  startTime: word["start"]?.double, endTime: word["end"]?.double))
                        }
                    } else if let chars = data["chars"]?.arrayValue, !chars.isEmpty {
                        for char in chars {
                            guard let text = char["char"]?.string else { throw EngineError.badResponse("'char'") }
                            result.audio.characters.append(TimedString(text: text, startTime: char["start"]?.double,
                                                                       endTime: char["end"]?.double))
                        }
                    }
                case "done":
                    return result
                case "error":
                    throw APIError("LiveKit Inference TTS returned error: \(textMessage)")
                default:
                    break
                }
            }
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    /// `_retire`: acknowledge the handoff and close; the pool then opens the next connection elsewhere.
    static func retire(_ connection: LiveKitInferenceConnection) async {
        let id = connection.handoffID.withLock { $0 } ?? ""
        try? await connection.socket.send(text: PyJSON.object([("type", "session.handoff.complete"), ("handoff_id", .string(id))]).encoded())
        await connection.socket.close()
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        let (model, _) = LiveKitInference.parseModelString(voice.voiceID)
        return StreamCapabilities(streaming: true, alignedTranscript: LiveKitInference.hasAlignedTranscript(model: model, extraKwargs: Self.bookExtra(for: model)))
    }

    func pool(_ opts: LiveKitInferenceOptions, credentials: Credentials, ws: any WebSocketTransport) throws -> ConnectionPool<LiveKitInferenceConnection> {
        let (key, secret) = try Self.secrets(credentials)
        // the session.create message fixes the model, voice and language for the connection, so they key the pool
        return pools.inferencePool(credentials: credentials, settings: opts.sessionCreatePayload().encoded()) {
            ConnectionPool<LiveKitInferenceConnection>(
                maxSessionDuration: 300, markRefreshedOnGet: true,
                connect: { timeout in try await Self.connect(options: opts, apiKey: key, apiSecret: secret, ws: ws, timeout: timeout) },
                close: { connection in await connection.socket.close() },
                connectTimeout: opts.connectOptions.timeout)
        }
    }

    /// One segment over a pooled connection; a handoff retires the connection after the run.
    func segment(_ request: SynthesisRequest, credentials: Credentials, ws: any WebSocketTransport, connect: APIConnectOptions,
                 progress: RetryLoop.StreamAttempt) async throws -> (SpeechClip, LiveKitFallbackActivated?) {
        let opts = options(for: request.voice, language: request.language, credentials: credentials, connect: connect)
        let pool = try pool(opts, credentials: credentials, ws: ws)
        let connection = try await pool.get(timeout: connect.timeout)
        let result: RunResult
        do {
            result = try await Self.run(text: request.text, options: opts, connection: connection, connectOptions: connect, progress: progress)
        } catch {
            await pool.remove(connection)
            throw error
        }
        if connection.handoffID.withLock({ $0 }) != nil {
            await pool.remove(connection)
            await Self.retire(connection)
            await pool.prewarm()
        } else {
            await pool.put(connection)
        }
        let clip = ProviderClip.make(result.audio, encoding: .pcm16(sampleRate: opts.sampleRate, channels: 1), text: request.text)
        return (clip, result.fallback)
    }

    /// Upstream's `synthesize` runs a stream; so does this, through `ws`.
    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let progress = RetryLoop.StreamAttempt()
        progress.startSegment()
        return try await ProviderErrors.mapped {
            let (clip, fallback) = try await segment(request, credentials: credentials, ws: ws, connect: .default, progress: progress)
            // ours: a clip a fallback said names its voice, so the cache keeps it under that voice
            var spoken = clip
            if let fallback { spoken.spokenBy = Self.voice(request.voice, spokenAfter: fallback) }
            return spoken
        }
    }

    /// Ours: the voice a fallback answered with, as a voice of this service.
    static func voice(_ asked: VoiceInfo, spokenAfter fallback: LiveKitFallbackActivated) -> VoiceInfo {
        var voice = asked
        voice.voiceID = fallback.model + (fallback.voice.isEmpty ? "" : ":\(fallback.voice)")
        voice.name = fallback.voice.isEmpty ? fallback.model : fallback.voice
        return voice
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        _ = try Self.secrets(credentials)
        let base = self
        return SegmentSession(synthesize: { request in
            let outcome = Mutex<(SpeechClip, LiveKitFallbackActivated?)?>(nil)
            try await RetryLoop.streamed(pushedText: { request.text }, expectedSegments: { 1 }, options: connect,
                                         delay: ClipBridge.honouringRetryAfter) { _, progress in
                progress.startSegment()
                let value = try await base.segment(request, credentials: credentials, ws: ws, connect: connect, progress: progress)
                outcome.withLock { $0 = value }
            }
            let (clip, fallback) = outcome.withLock { $0 } ?? (SpeechClip(audio: Data(), format: "wav"), nil)
            // ours: the cache keeps the clip under the voice that spoke
            let voice = fallback.map { Self.voice(request.voice, spokenAfter: $0) } ?? request.voice
            return SegmentResult(clip: clip, voice: voice)
        }, maxInFlight: 3)
    }

    /// Warms the gateway connection of the voice and language about to read: the connection's first message
    /// fixes them, so a connection opened for another voice would not be used.
    public func prewarm(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) async {
        guard let pool = try? pool(options(for: voice, language: language, credentials: credentials, connect: .default),
                                   credentials: credentials, ws: ws) else { return }
        await pool.prewarm()
    }

    public func forget() async { await pools.close(kind: .liveKit) }

    // MARK: Ours: key check, voices

    /// A key and secret can only be tried on the gateway's socket, which `check` has no transport for; it makes
    /// sure a token can be signed and says the rest is checked on first use.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let (key, secret) = try Self.secrets(credentials)
        _ = try LiveKitAccessToken.create(apiKey: key, apiSecret: secret)
        return ServiceStatus(ok: true, message: "Key and secret saved; checked when a voice first speaks")
    }

    /// Every model the gateway names, each with the provider's default voice.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        _ = try Self.secrets(credentials)
        return LiveKitInference.models.filter { $0.contains("/") }.map { model in
            let parts = model.split(separator: "/").map(String.init)
            let provider = parts[0].prefix(1).uppercased() + parts[0].dropFirst()
            let timings = LiveKitInference.hasAlignedTranscript(model: model, extraKwargs: Self.bookExtra(for: model))
            return VoiceInfo(engine: .liveKit, voiceID: model, name: "\(provider) \(parts.dropFirst().joined(separator: "/"))",
                             languages: [], detail: "Default voice", model: "", timings: timings)
        }
    }
}

extension SocketPools {
    /// The gateway's connections, shared across sessions with the same credentials and settings.
    func inferencePool(credentials: Credentials, settings: String,
                       make: () -> ConnectionPool<LiveKitInferenceConnection>) -> ConnectionPool<LiveKitInferenceConnection> {
        shared(["liveKit", credentials.keyID, credentials.key, credentials.address, settings].joined(separator: "\u{1F}"),
               kind: .liveKit, close: { await $0.close() }, make: make)
    }
}
