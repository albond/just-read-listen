// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-neuphonic/livekit/plugins/neuphonic/tts.py and models.py.
// The voice list, the key check and the mapping to our errors are ours.

import Foundation

/// The options of the Neuphonic plugin (`_TTSOptions`).
public struct NeuphonicOptions: Sendable, Hashable {
    public static let defaultVoiceID = "8e9c4bc8-3979-48ab-8626-df53befc2090"
    public static let defaultBaseURL = "https://api.neuphonic.com"
    public static let authHeader = "x-api-key"
    /// `TTSLangCodes`.
    public static let languages = ["en", "nl", "es", "de", "hi", "en-hi", "ar"]

    public var langCode: LiveKitLanguageCode
    public var encoding: String
    public var sampleRate: Int
    public var voiceID: String
    public var speed: Double?
    public var baseURL: String
    public var jwtToken: String?

    public init(langCode: String = "en", encoding: String = "pcm_linear", voiceID: String = defaultVoiceID,
                speed: Double? = 1.0, sampleRate: Int = 22050, baseURL: String = defaultBaseURL, jwtToken: String? = nil) {
        self.langCode = LiveKitLanguageCode(langCode)
        self.encoding = encoding
        self.sampleRate = sampleRate
        self.voiceID = voiceID
        self.speed = speed
        self.baseURL = baseURL
        self.jwtToken = jwtToken
    }

    /// `update_options`: true when a value baked into the socket address was given, which upstream answers by
    /// invalidating the pool once.
    @discardableResult
    public mutating func update(langCode: String? = nil, voiceID: String? = nil, speed: Double?? = nil) -> Bool {
        var changed = false
        if let langCode { self.langCode = LiveKitLanguageCode(langCode); changed = true }
        if let voiceID { self.voiceID = voiceID; changed = true }
        if let speed { self.speed = speed; changed = true }
        return changed
    }

    /// `f"{speed}"`: Python's `str` of a float or of None.
    var speedText: String { speed.map { PyString.repr($0) } ?? "None" }

    /// `get_ws_url(...)` in `_connect_ws`, with the JWT appended when there is one.
    public var socketURL: String {
        let language = langCode.language
        var url = baseURL
        if let range = url.range(of: "http") { url = url.replacingCharacters(in: range, with: "ws") }
        url += "/speak/\(language)?speed=\(speedText)&lang_code=\(language)&encoding=\(encoding)&sampling_rate=\(sampleRate)&voice_id=\(voiceID)"
        if let jwtToken, !jwtToken.isEmpty { url += "&jwt_token=\(jwtToken)" }
        return url
    }

    /// The body `ChunkedStream._run` posts.
    public func sseBody(text: String) -> PyJSON {
        .object([
            ("text", .string(text)),
            ("voice_id", .string(voiceID)),
            ("lang_code", .string(langCode.language)),
            ("encoding", .string(encoding)),
            ("sampling_rate", .int(sampleRate)),
            ("speed", speed.map(PyJSON.float) ?? .null),
        ])
    }

    /// `_encoding_to_mime_type`: PCM unless the encoding names MP3.
    public var audioEncoding: AudioEncoding {
        encoding.hasPrefix("mp3") ? .mp3 : .pcm16(sampleRate: sampleRate, channels: 1)
    }
}

/// Neuphonic: whole clips over server-sent events (`ChunkedStream`) and sessions over the pooled WebSocket
/// (`SynthesizeStream`, one context per segment). No word times.
public struct NeuphonicEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .neuphonic }
    /// Ours: one book sentence per request.
    public var maxCharacters: Int { 2000 }

    public var options: NeuphonicOptions

    public var pools: SocketPools

    public init(options: NeuphonicOptions = NeuphonicOptions(), pools: SocketPools = .shared) {
        self.options = options
        self.pools = pools
    }

    /// The voice from the `VoiceInfo`; its language is the voice's own, else the book's.
    func options(for voice: VoiceInfo, language: String) -> NeuphonicOptions {
        var opts = options
        if !voice.voiceID.isEmpty { opts.voiceID = voice.voiceID }
        if let own = voice.languages.first, !own.isEmpty {
            opts.langCode = LiveKitLanguageCode(own)
        } else if !language.isEmpty {
            opts.langCode = LiveKitLanguageCode(language)
        }
        return opts
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    // MARK: ChunkedStream

    public static func sseRequest(text: String, options: NeuphonicOptions, apiKey: String?) throws -> URLRequest {
        guard let url = URL(string: "\(options.baseURL)/sse/speak/\(options.langCode.language)") else { throw EngineError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: ProviderHTTP.totalTimeout)
        request.httpMethod = "POST"
        if let apiKey, !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: NeuphonicOptions.authHeader) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = options.sseBody(text: text).data(.python)
        return request
    }

    /// `_parse_sse_message(message)`: nil for lines without "data"; an error status raises.
    public static func parseSSEMessage(_ message: String) throws -> PyJSON? {
        let line = PyString.strip(message)
        guard !line.isEmpty, line.contains("data") else { return nil }
        guard let separator = line.range(of: ": ") else { throw EngineError.badResponse("not enough values to unpack") }
        let parsed = try PyCompat.loads(String(line[separator.upperBound...]))
        if let errors = parsed["errors"], errors != .null {
            throw EngineError.badResponse("received error status \(parsed["status_code"].map { $0.string ?? PyCompat.repr($0) } ?? "None"):\(PyCompat.repr(errors))")
        }
        return parsed
    }

    /// `ChunkedStream._run`. Anything raised while reading becomes `APIConnectionError()`.
    public static func chunked(text: String, options: NeuphonicOptions, apiKey: String?, transport: any HTTPTransport) async throws -> Data {
        let request = try sseRequest(text: text, options: options, apiKey: apiKey)
        let data: Data
        do {
            data = try await ProviderHTTP.send(request, transport: transport).0
        } catch {
            switch error {
            case .timeout: throw APIError.timeout()
            case .response(let status, let message, let headers, _):
                var api = APIError.fromHTTP(message, status: status)
                api.retryAfter = headers["retry-after"].flatMap(retryAfterSeconds)
                throw api
            case .other(let cause): throw APIError.connection(cause: cause)
            }
        }
        do {
            var audio = Data()
            for line in ProviderHTTP.lines(data) {
                guard let message = String(data: line, encoding: .utf8) else { throw EngineError.badResponse("not UTF-8") }
                if message.isEmpty { continue }
                if let parsed = try parseSSEMessage(message), let value = parsed.pyGet("data", "audio"), value != .null {
                    audio.append(try PyCompat.b64decode(value.string ?? ""))
                }
            }
            return audio
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let opts = options(for: request.voice, language: request.language)
        let audio = try await ProviderErrors.mapped {
            try await Self.chunked(text: request.text, options: opts, apiKey: key, transport: transport)
        }
        var segment = SegmentAudio()
        if !audio.isEmpty { segment.pieces = [audio] }
        return ProviderClip.make(segment, encoding: opts.audioEncoding, text: request.text)
    }

    // MARK: SynthesizeStream

    public static let sentenceTokenizer = BlingfireSentenceTokenizer()

    public static func socketRequest(options: NeuphonicOptions, apiKey: String?) throws -> URLRequest {
        guard let url = URL(string: options.socketURL) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        if let apiKey, !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: NeuphonicOptions.authHeader) }
        return request
    }

    /// The message `send_task` writes for a sentence.
    public static func socketMessage(token: String, contextID: String) -> String {
        PyJSON.object([("text", .string("\(token)<STOP>")), ("context_id", .string(contextID))]).encoded()
    }

    /// `_run_ws` for one segment: one context, a `<STOP>` per sentence, audio until every sentence has stopped.
    /// Every failure becomes `APIConnectionError()`, as upstream's `_run` wraps them.
    public static func run(text: String, socket: any WebSocketConnection, progress: RetryLoop.StreamAttempt,
                           segmentID: String = LiveKitTokenizer.shortUUID(), bytesPerSecond: Double?,
                           timeout: Double = APIConnectOptions.default.timeout) async throws -> SegmentAudio {
        var audio = SegmentAudio()
        do {
            var chunks = 0
            for token in ProviderSessions.tokens(sentenceTokenizer, text) {
                chunks += 1
                try await socket.send(text: socketMessage(token: token, contextID: segmentID))
            }
            while chunks > 0 {
                let message: WebSocketMessage
                do {
                    message = try await socket.receive(timeout: timeout)
                } catch let closed as WebSocketClosed {
                    throw APIError.status("NeuPhonic websocket connection closed unexpectedly", statusCode: closed.code == 0 ? -1 : closed.code,
                                          body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                }
                guard let textMessage = ProviderSessions.text(message) else { continue }
                guard let response = try? PyCompat.loads(textMessage) else { continue }
                if response["type"]?.string == "error" {
                    throw APIError("NeuPhonic returned error: \(PyCompat.repr(response))")
                }
                let data = response["data"] ?? .object([])
                let context = data["context_id"]
                if let value = data["audio"], value.pyTruthy, let encoded = value.string, context == .string(segmentID) {
                    // a piece that does not decode is skipped (upstream logs it)
                    if let bytes = try? PyCompat.b64decode(encoded), !bytes.isEmpty {
                        audio.push(bytes, progress: progress, bytesPerSecond: bytesPerSecond)
                    }
                }
                if data["stop"]?.pyTruthy ?? false { chunks -= 1 }
                if context != .string(segmentID) { break }
            }
            return audio
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    func pool(_ opts: NeuphonicOptions, key: String, credentials: Credentials, ws: any WebSocketTransport,
              options connect: APIConnectOptions) -> WebSocketPool {
        // language, voice and speed are in the address, so they key the pool, as upstream invalidates on a change
        pools.pool(kind: kind, credentials: credentials, settings: opts.socketURL, transport: ws, options: connect,
                                maxSessionDuration: 300, markRefreshedOnGet: true) {
            try Self.socketRequest(options: opts, apiKey: key)
        }
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        return ProviderSessions.segments(options: connect) { request, progress in
            let opts = base.options(for: request.voice, language: request.language)
            let pool = base.pool(opts, key: key, credentials: credentials, ws: ws, options: connect)
            let rate: Double? = opts.audioEncoding == .mp3 ? nil : Double(opts.sampleRate * 2)
            let audio = try await ProviderSessions.pooled(pool) { socket in
                try await Self.run(text: request.text, socket: socket, progress: progress, bytesPerSecond: rate, timeout: connect.timeout)
            }
            return ProviderClip.make(audio, encoding: opts.audioEncoding, text: request.text)
        }
    }

    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.close(kind: kind) }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? Self.key(credentials) else { return }
        await pool(options, key: key, credentials: credentials, ws: ws, options: .default).prewarm()
    }

    // MARK: Ours: key check, voices

    func voiceList(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [[String: Any]] {
        guard let url = URL(string: options.baseURL + "/voices") else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue(try Self.key(credentials), forHTTPHeaderField: NeuphonicOptions.authHeader)
        let (data, _) = try await transport.checked(request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.badResponse("The voice list was not understood.")
        }
        let inner = object["data"] as? [String: Any] ?? object
        return inner["voices"] as? [[String: Any]] ?? []
    }

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        _ = try await voiceList(credentials, transport: transport)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        try await voiceList(credentials, transport: transport).compactMap { item in
            guard let id = item["voice_id"] as? String ?? item["id"] as? String, !id.isEmpty else { return nil }
            let language = item["lang_code"] as? String ?? ""
            let name = (item["voice_name"] as? String ?? item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let tags = (item["tags"] as? [String] ?? []).joined(separator: " · ")
            return VoiceInfo(engine: .neuphonic, voiceID: id, name: name, languages: language.isEmpty ? [] : [language],
                             detail: tags, model: "")
        }
    }
}
