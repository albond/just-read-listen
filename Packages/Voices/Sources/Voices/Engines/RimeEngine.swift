// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notices: Copyright 202 LiveKit, Inc.; Copyright 2026 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-rime/livekit/plugins/rime/tts.py (TTS, ChunkedStream, _model_params,
// _ws_url), _legacy_websocket_adapter.py (LegacyWebSocketAdapter, _LegacyWebSocketSynthesizeStream),
// models.py and langs.py. The v1 WebSocket interface (a custom `websocket_url`) is not ported. The key check,
// the voice list and the choice of language from the book are ours.

import Foundation

/// Rime: one HTTP request per clip (`CloudEngine`), or the WS3 WebSocket with word times (`StreamingEngine`).
public struct RimeEngine: CloudEngine, StreamingEngine {
    public static let httpURL = "https://users.rime.ai/v1/rime-tts"
    public static let websocketBaseURL = "wss://users-ws.rime.ai"
    /// Ours: Rime's public voice list.
    public static let voicesURL = URL(string: "https://users.rime.ai/data/voices/all-v2.json")!
    public static let codaModelTimeout = 60.0 * 4
    public static let mistModelTimeout = 30.0
    public static let codaDefaultSampleRate = 24000
    public static let mistV2DefaultSampleRate = 22050
    public static let mistV3DefaultSampleRate = 24000
    public static let modelCoda = "coda"
    public static let modelMistV2 = "mistv2"
    public static let modelMistV3 = "mistv3"
    public static let defaultMistVoice = "cove"
    public static let defaultCodaVoice = "lyra"
    /// `TTSModels`.
    public static let models = ["mistv2", "mistv3", "coda"]
    /// `TTSLangs`.
    public static let languages = ["eng", "spa", "fra", "ger", "hin"]
    /// `LegacyWebSocketAdapter._new_pool`.
    public static let maxSessionDuration = 300.0

    /// A Coda pronunciation override: `CustomLexiconEntry`.
    public struct LexiconEntry: Sendable, Hashable {
        public var spelling: String
        public var pronunciation: String
        public init(spelling: String, pronunciation: String) {
            self.spelling = spelling
            self.pronunciation = pronunciation
        }
    }

    /// `_TTSOptions` with `_CodaOptions` and `_MistOptions`; nil is upstream's `NOT_GIVEN`.
    public struct Options: Sendable, Hashable {
        public var language: String? = "eng"
        public var sampleRate: Int?
        public var timeScaleFactor: Double?
        // Coda
        public var repetitionPenalty: Double?
        public var temperature: Double?
        public var topP: Double?
        public var maxTokens: Int?
        public var customLexicon: [LexiconEntry] = []
        // Coda and Mist
        public var speedAlpha: Double?
        // Mist
        public var reduceLatency: Bool?
        public var pauseBetweenBrackets: Bool?
        public var phonemizeBetweenBrackets: Bool?
        /// The WS3 `segment` parameter.
        public var segment = "bySentence"

        public init() {}
    }

    public var kind: EngineKind { .rime }
    /// Rime's limit for one request (not from LiveKit).
    public var maxCharacters: Int { 500 }

    public var options: Options
    public let pools: ProviderPools

    public init(options: Options = Options(), pools: ProviderPools = ProviderPools()) {
        self.options = options
        self.pools = pools
    }

    // MARK: models.py

    public static func isMistModel(_ model: String) -> Bool { model.hasPrefix("mist") }
    public static func supportsTimeScaleFactor(_ model: String) -> Bool { model != modelMistV2 }
    public static func supportsReduceLatency(_ model: String) -> Bool { model == modelMistV2 }

    /// `_timeout_for_model`.
    public static func timeout(for model: String) -> Double { model == modelCoda ? codaModelTimeout : mistModelTimeout }

    /// `_default_sample_rate`.
    public static func defaultSampleRate(_ model: String) -> Int {
        if model == modelCoda { return codaDefaultSampleRate }
        if model == modelMistV3 { return mistV3DefaultSampleRate }
        return mistV2DefaultSampleRate
    }

    /// The speaker when none is given.
    public static func defaultSpeaker(_ model: String) -> String {
        if isMistModel(model) { return defaultMistVoice }
        if model == modelCoda { return defaultCodaVoice }
        return "astra"
    }

    /// `_model_params`: the per-model fields shared by the HTTP body and the WS3 query.
    public static func modelParams(_ options: Options, model: String) -> [(String, PyJSON)] {
        var params: [(String, PyJSON)] = []
        if let language = options.language { params.append(("lang", .string(language))) }
        if let factor = options.timeScaleFactor, supportsTimeScaleFactor(model) { params.append(("timeScaleFactor", .float(factor))) }
        if model == modelCoda {
            if let v = options.repetitionPenalty { params.append(("repetition_penalty", .float(v))) }
            if let v = options.temperature { params.append(("temperature", .float(v))) }
            if let v = options.topP { params.append(("top_p", .float(v))) }
            if let v = options.maxTokens { params.append(("max_tokens", .int(v))) }
            if let v = options.speedAlpha { params.append(("speedAlpha", .float(v))) }
        } else if isMistModel(model) {
            if let v = options.speedAlpha { params.append(("speedAlpha", .float(v))) }
            if let v = options.pauseBetweenBrackets { params.append(("pauseBetweenBrackets", .bool(v))) }
            if let v = options.phonemizeBetweenBrackets { params.append(("phonemizeBetweenBrackets", .bool(v))) }
        }
        return params
    }

    // MARK: Ours: language, key check, voices

    /// Rime's language for a book's language; upstream's default "eng" otherwise.
    public static func language(for tag: String) -> String {
        ["en": "eng", "es": "spa", "fr": "fra", "de": "ger", "hi": "hin"][LanguageTag.base(tag)] ?? "eng"
    }

    static let bcp47: [String: String] = ["eng": "en", "spa": "es", "fra": "fr", "ger": "de", "hin": "hi"]

    /// Rime has no free key check: this says a short word with the cheapest model.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let voice = VoiceInfo(engine: .rime, voiceID: Self.defaultMistVoice, name: "", languages: [], model: Self.modelMistV2)
        var request = try httpRequest(SynthesisRequest(text: "Hi.", voice: voice, language: "en"), credentials: credentials)
        request.timeoutInterval = 30
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// Rime's public list, `{model: {language: [speaker, ...]}}`, for the models the plugin knows. When it cannot
    /// be read, the plugin's default speakers are given.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        // a voice list only for a set-up service, as every engine
        _ = try ProviderPort.key(credentials)
        var result: [VoiceInfo] = []
        if let (data, _) = try? await transport.checked(URLRequest(url: Self.voicesURL)),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for model in [Self.modelCoda, Self.modelMistV3, Self.modelMistV2] {
                guard let byLanguage = object[model] as? [String: Any] else { continue }
                for (language, names) in byLanguage.sorted(by: { $0.key < $1.key }) {
                    for name in (names as? [String] ?? []) where !name.isEmpty {
                        let tag = Self.bcp47[language] ?? language
                        result.append(VoiceInfo(engine: .rime, voiceID: name, name: name.capitalized, languages: [tag],
                                                detail: model.capitalized, model: model, timings: false))
                    }
                }
            }
        }
        if result.isEmpty {
            result = [
                VoiceInfo(engine: .rime, voiceID: Self.defaultCodaVoice, name: "Lyra", languages: ["en"], detail: "Coda", model: Self.modelCoda),
                VoiceInfo(engine: .rime, voiceID: Self.defaultMistVoice, name: "Cove", languages: ["en"], detail: "Mistv3", model: Self.modelMistV3),
                VoiceInfo(engine: .rime, voiceID: Self.defaultMistVoice, name: "Cove", languages: ["en"], detail: "Mistv2", model: Self.modelMistV2),
            ]
        }
        return result
    }

    // MARK: HTTP (ChunkedStream)

    func resolved(_ voice: VoiceInfo, language: String) -> (model: String, speaker: String, options: Options, sampleRate: Int) {
        let model = voice.model.isEmpty ? Self.modelCoda : voice.model
        let speaker = voice.voiceID.isEmpty ? Self.defaultSpeaker(model) : voice.voiceID
        var options = self.options
        if options.language != nil { options.language = Self.language(for: language) }
        return (model, speaker, options, options.sampleRate ?? Self.defaultSampleRate(model))
    }

    /// The body in the plugin's order: `speaker`, `text`, `modelId`, the model's fields, `samplingRate`, then
    /// `customLexicon` (Coda) and `reduceLatency` (Mist v2) when given.
    public static func httpPayload(text: String, model: String, speaker: String, options: Options, sampleRate: Int) -> PyJSON {
        var payload: [(String, PyJSON)] = [("speaker", .string(speaker)), ("text", .string(text)), ("modelId", .string(model))]
        payload += modelParams(options, model: model)
        payload.append(("samplingRate", .int(sampleRate)))
        if model == modelCoda, !options.customLexicon.isEmpty {
            payload.append(("customLexicon", .array(options.customLexicon.map {
                .object([("spelling", .string($0.spelling)), ("pronunciation", .string($0.pronunciation))])
            })))
        }
        if isMistModel(model), supportsReduceLatency(model), let reduce = options.reduceLatency {
            payload.append(("reduceLatency", .bool(reduce)))
        }
        return .object(payload)
    }

    func httpRequest(_ request: SynthesisRequest, credentials: Credentials) throws -> URLRequest {
        let r = resolved(request.voice, language: request.language)
        guard let url = URL(string: ProviderPort.baseURL(credentials, default: Self.httpURL)) else { throw EngineError.notConfigured }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = Self.timeout(for: r.model)
        urlRequest.setValue("audio/pcm", forHTTPHeaderField: "accept")
        urlRequest.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        urlRequest.httpBody = Self.httpPayload(text: request.text, model: r.model, speaker: r.speaker, options: r.options,
                                               sampleRate: r.sampleRate).data(.python)
        return urlRequest
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let urlRequest = try httpRequest(request, credentials: credentials)
        let sampleRate = resolved(request.voice, language: request.language).sampleRate
        do {
            let (data, response) = try await transport.send(urlRequest)
            try ProviderPort.raiseForStatus(data, response)
            // non-audio data is logged upstream and gives no audio, which the retry loop then reports
            guard ProviderPort.contentType(response).hasPrefix("audio"), !data.isEmpty else { throw ProviderPort.noAudio(request.text) }
            return ClipBridge.clip(pcm: data, sampleRate: sampleRate, text: request.text)
        } catch let failure as ProviderPort.ResponseError {
            // `from None`: nothing from the answer is chained
            var error = APIError.status("Rime HTTP request failed", statusCode: failure.status, requestID: nil, body: nil)
            error.retryAfter = failure.retryAfter
            throw error
        } catch let error as APIError {
            throw error
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection("Rime HTTP request failed")
        }
    }

    // MARK: WS3 (legacy WebSocket)

    /// `_ws_url`: `speaker`, `modelId`, `audioFormat`, `samplingRate`, `segment`, then the model's fields, with
    /// booleans as "true"/"false".
    public static func websocketURL(model: String, speaker: String, options: Options, sampleRate: Int) -> URL {
        var params: [(String, PyJSON)] = [
            ("speaker", .string(speaker)), ("modelId", .string(model)), ("audioFormat", "pcm"),
            ("samplingRate", .int(sampleRate)), ("segment", .string(options.segment)),
        ]
        params += modelParams(options, model: model)
        let encoded: [(String, PyURLEncode.Value)] = params.map { key, value in
            switch value {
            case .bool(let b): (key, .string(b ? "true" : "false"))
            case .int(let i): (key, .int(i))
            case .float(let d): (key, .float(d))
            case .string(let s): (key, .string(s))
            default: (key, .string(value.encoded()))
            }
        }
        return URL(string: "\(websocketBaseURL)/ws3?\(PyURLEncode.urlencode(encoded))")!
    }

    /// A transport failure while connecting, kept apart so the stream's handler maps it as it maps aiohttp's.
    struct SocketFailure: Error { var error: any Error }

    func pool(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) throws
        -> (pool: ConnectionPool<PooledSocket>, sampleRate: Int) {
        let key = try ProviderPort.key(credentials)
        let r = resolved(voice, language: language)
        let url = Self.websocketURL(model: r.model, speaker: r.speaker, options: r.options, sampleRate: r.sampleRate)
        let pool = pools.pool(url.absoluteString + ProviderPools.hash(key)) {
            ConnectionPool<PooledSocket>(maxSessionDuration: Self.maxSessionDuration, markRefreshedOnGet: true,
                                         connect: { timeout in
                                             var request = URLRequest(url: url)
                                             request.timeoutInterval = timeout
                                             request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                                             do {
                                                 return PooledSocket(try await ws.connect(request))
                                             } catch {
                                                 if ProviderPort.isCancellation(error) { throw CancellationError() }
                                                 throw SocketFailure(error: error)
                                             }
                                         },
                                         close: { socket in await Self.close(socket.connection) })
        }
        return (pool, r.sampleRate)
    }

    /// `LegacyWebSocketAdapter._close`: says end of stream, waits up to a second for the answer, then closes.
    static func close(_ connection: any WebSocketConnection) async {
        do {
            try await connection.send(text: PyJSON.object([("operation", "eos")]).encoded(.python))
            _ = try? await ProviderPort.receive(connection, timeout: 1.0)
        } catch {
            // upstream logs "error during Rime WebSocket close sequence"
        }
        await connection.close()
    }

    /// The frames of one stream: each sentence of `blingfire.SentenceTokenizer()`'s stream with a space after
    /// it, then the flush. No frames at all for text with no sentences.
    public static func frames(for text: String, contextID: String,
                              tokenizer: BlingfireSentenceTokenizer = BlingfireSentenceTokenizer()) -> [String] {
        var stream = tokenizer.stream()
        _ = try? stream.push(text)
        _ = try? stream.endInput()
        let sentences = stream.events.map(\.token)
        guard !sentences.isEmpty else { return [] }
        return sentences.map { PyJSON.object([("text", .string($0 + " ")), ("contextId", .string(contextID))]).encoded(.python) }
            + [PyJSON.object([("operation", "flush"), ("contextId", .string(contextID))]).encoded(.python)]
    }

    /// `_LegacyWebSocketSynthesizeStream._run` with its error handling. Returns the words with their times.
    /// Upstream sends and receives in two tasks, the receiver starting after the first frame; here the frames are
    /// sent first, which puts the same frames on the wire in the same order.
    static func runWS3(_ text: String, pool: ConnectionPool<PooledSocket>, timeout: Double, contextID: String = LiveKitTokenizer.shortUUID(),
                       audio: @escaping @Sendable (Data) -> Void) async throws -> [TimedString] {
        let requestID = LiveKitTokenizer.shortUUID()
        let frames = frames(for: text, contextID: contextID)
        do {
            return try await pool.withConnection(timeout: timeout) { socket in
                let connection = socket.connection
                var words: [TimedString] = []
                // empty input: nothing is sent and nothing is awaited
                if frames.isEmpty { return words }
                for frame in frames { try await connection.send(text: frame) }
                while true {
                    let message: WebSocketMessage
                    do {
                        message = try await ProviderPort.receive(connection, timeout: timeout)
                    } catch is WebSocketClosed {
                        throw APIError.status("Rime ws closed unexpectedly", requestID: requestID)
                    } catch let error as APIError where error.kind == .timeout {
                        throw error
                    } catch {
                        if ProviderPort.isCancellation(error) { throw CancellationError() }
                        throw APIError.connection("Rime WebSocket transport error")
                    }
                    // upstream logs "unexpected Rime ws message type"
                    guard case .text(let payload) = message else { continue }
                    let data = try ProviderPort.jsonLoads(payload)
                    switch data["type"]?.string {
                    case "chunk":
                        guard let chunk = data["data"]?.string else { throw APIError("KeyError: 'data'") }
                        audio(try ProviderPort.b64decode(chunk))
                    case "timestamps":
                        let stamps = data["word_timestamps"]
                        let list = stamps?["words"]?.arrayValue ?? []
                        let starts = stamps?["start"]?.arrayValue ?? []
                        let ends = stamps?["end"]?.arrayValue ?? []
                        for index in 0..<min(list.count, starts.count, ends.count) {
                            words.append(TimedString(text: (list[index].string ?? "") + " ", startTime: starts[index].double,
                                                     endTime: ends[index].double))
                        }
                    case "done":
                        return words
                    case "error":
                        throw APIError("Rime WebSocket request failed")
                    default:
                        continue
                    }
                }
            }
        } catch let failure as SocketFailure {
            if ProviderPort.isTimeout(failure.error) { throw APIError.timeout() }
            if let refused = ProviderPort.handshakeFailure(failure.error) {
                throw APIError.status("Rime WebSocket request failed", statusCode: refused.status, requestID: nil, body: nil)
            }
            throw APIError.connection("Rime WebSocket request failed")
        } catch let error as APIError {
            if error.kind == .timeout { throw APIError.timeout() }
            throw error
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection("Rime WebSocket request failed")
        }
    }

    /// `TTSCapabilities(streaming=use_websocket, aligned_transcript=...)`: the WS3 stream gives word times.
    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: true)
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let (pool, sampleRate) = try pool(voice: voice, language: language, credentials: credentials, ws: ws)
        await pool.prewarm()
        let timeout = options.timeout
        return ProviderStreamSession(sampleRate: sampleRate, options: options) { segment, audio in
            try await Self.runWS3(segment.text, pool: pool, timeout: timeout, audio: audio)
        }
    }

    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.closeAll() }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? ProviderPort.key(credentials) else { return }
        for pool in pools.pools(matching: ProviderPools.hash(key)) { await pool.prewarm() }
    }

    public func prewarm(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) async {
        guard let (pool, _) = try? pool(voice: voice, language: language, credentials: credentials, ws: ws) else { return }
        await pool.prewarm()
    }
}
