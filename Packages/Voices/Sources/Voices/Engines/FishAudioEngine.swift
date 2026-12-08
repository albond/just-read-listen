// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-fishaudio/livekit/plugins/fishaudio/tts.py and models.py.
// The voice list, the key check and the mapping to our errors are ours.

import Foundation

/// The options of the Fish Audio plugin (`_TTSOptions`), checked as its constructor and `update_options` check
/// them. A nil value is upstream's `NOT_GIVEN`.
public struct FishAudioOptions: Sendable, Hashable {
    public static let defaultModel = "s3-pro"
    public static let defaultVoiceID = "933563129e564b19a115bedd57b7406a"
    public static let defaultBaseURL = "https://api.fish.audio"
    public static let numChannels = 1
    /// `_DEFAULT_SAMPLE_RATE`.
    public static let defaultSampleRate: [String: Int] = ["opus": 48000, "pcm": 24000, "wav": 24000, "mp3": 32000]

    public var model: String
    public var outputFormat: String
    public var sampleRate: Int
    public var voiceID: String?
    public var baseURL: String
    public var latencyMode: String
    public var chunkLength: Int
    public var speed: Double?
    public var volume: Double?
    public var temperature: Double
    public var topP: Double
    public var mp3Bitrate: Int
    public var opusBitrate: Int
    public var normalize: Bool
    public var normalizeLoudness: Bool?
    public var maxNewTokens: Int?
    public var minChunkLength: Int?
    public var conditionOnPreviousChunks: Bool?
    public var earlyStopThreshold: Double?

    /// `TTS.__init__`'s checks and defaults. `normalize_loudness` is dropped for `s1` (upstream logs a warning).
    public init(model: String = defaultModel, voiceID: String? = defaultVoiceID, outputFormat: String = "wav",
                sampleRate: Int? = nil, baseURL: String? = nil, latencyMode: String = "balanced", chunkLength: Int = 100,
                speed: Double? = nil, volume: Double? = nil, temperature: Double = 0.7, topP: Double = 0.7,
                mp3Bitrate: Int = 64, opusBitrate: Int = 64000, normalize: Bool = true, normalizeLoudness: Bool? = nil,
                maxNewTokens: Int? = nil, minChunkLength: Int? = nil, conditionOnPreviousChunks: Bool? = nil,
                earlyStopThreshold: Double? = nil) throws(ProviderOptionError) {
        let resolvedRate: Int
        if let sampleRate {
            if outputFormat == "opus" && sampleRate != 48000 {
                throw ProviderOptionError("Fish Audio only supports 48000 Hz for opus output; got sample_rate=\(sampleRate)")
            }
            resolvedRate = sampleRate
        } else {
            resolvedRate = Self.defaultSampleRate[outputFormat] ?? 24000
        }
        if !(100...300).contains(chunkLength) { throw ProviderOptionError("chunk_length must be between 100 and 300") }
        if !(0...1).contains(temperature) { throw ProviderOptionError("temperature must be between 0 and 1") }
        if !(0...1).contains(topP) { throw ProviderOptionError("top_p must be between 0 and 1") }
        if let maxNewTokens, maxNewTokens < 0 { throw ProviderOptionError("max_new_tokens must be non-negative") }
        if let minChunkLength, !(0...100).contains(minChunkLength) {
            throw ProviderOptionError("min_chunk_length must be between 0 and 100")
        }
        if let earlyStopThreshold, !(0...1).contains(earlyStopThreshold) {
            throw ProviderOptionError("early_stop_threshold must be between 0 and 1")
        }
        self.model = model
        self.outputFormat = outputFormat
        self.sampleRate = resolvedRate
        self.voiceID = voiceID
        self.baseURL = baseURL ?? Self.defaultBaseURL
        self.latencyMode = latencyMode
        self.chunkLength = chunkLength
        self.speed = speed
        self.volume = volume
        self.temperature = temperature
        self.topP = topP
        self.mp3Bitrate = mp3Bitrate
        self.opusBitrate = opusBitrate
        self.normalize = normalize
        self.normalizeLoudness = model == "s1" ? nil : normalizeLoudness
        self.maxNewTokens = maxNewTokens
        self.minChunkLength = minChunkLength
        self.conditionOnPreviousChunks = conditionOnPreviousChunks
        self.earlyStopThreshold = earlyStopThreshold
    }

    /// `update_options`: each given value, checked in upstream's order; a check that fails leaves the values set
    /// before it in place, as upstream does. Returns true when the model changed, which upstream answers by
    /// invalidating the socket pool.
    @discardableResult
    public mutating func update(model: String? = nil, voiceID: String? = nil, latencyMode: String? = nil,
                                chunkLength: Int? = nil, speed: Double? = nil, volume: Double? = nil,
                                temperature: Double? = nil, topP: Double? = nil, mp3Bitrate: Int? = nil,
                                opusBitrate: Int? = nil, normalize: Bool? = nil, normalizeLoudness: Bool? = nil,
                                maxNewTokens: Int? = nil, minChunkLength: Int? = nil,
                                conditionOnPreviousChunks: Bool? = nil, earlyStopThreshold: Double? = nil) throws(ProviderOptionError) -> Bool {
        var invalidate = false
        if let model, model != self.model {
            self.model = model
            invalidate = true
            if model == "s1" && self.normalizeLoudness != nil { self.normalizeLoudness = nil }
        }
        if let voiceID { self.voiceID = voiceID }
        if let latencyMode { self.latencyMode = latencyMode }
        if let chunkLength {
            if !(100...300).contains(chunkLength) { throw ProviderOptionError("chunk_length must be between 100 and 300") }
            self.chunkLength = chunkLength
        }
        if let speed { self.speed = speed }
        if let volume { self.volume = volume }
        if let temperature {
            if !(0...1).contains(temperature) { throw ProviderOptionError("temperature must be between 0 and 1") }
            self.temperature = temperature
        }
        if let topP {
            if !(0...1).contains(topP) { throw ProviderOptionError("top_p must be between 0 and 1") }
            self.topP = topP
        }
        if let mp3Bitrate { self.mp3Bitrate = mp3Bitrate }
        if let opusBitrate { self.opusBitrate = opusBitrate }
        if let normalize { self.normalize = normalize }
        if let normalizeLoudness, self.model != "s1" { self.normalizeLoudness = normalizeLoudness }
        if let maxNewTokens {
            if maxNewTokens < 0 { throw ProviderOptionError("max_new_tokens must be non-negative") }
            self.maxNewTokens = maxNewTokens
        }
        if let minChunkLength {
            if !(0...100).contains(minChunkLength) { throw ProviderOptionError("min_chunk_length must be between 0 and 100") }
            self.minChunkLength = minChunkLength
        }
        if let conditionOnPreviousChunks { self.conditionOnPreviousChunks = conditionOnPreviousChunks }
        if let earlyStopThreshold {
            if !(0...1).contains(earlyStopThreshold) { throw ProviderOptionError("early_stop_threshold must be between 0 and 1") }
            self.earlyStopThreshold = earlyStopThreshold
        }
        return invalidate
    }

    public func httpURL(_ path: String) -> String { baseURL + path }

    /// `get_ws_url`: the first "http" becomes "ws".
    public func wsURL(_ path: String) -> String {
        guard let range = baseURL.range(of: "http") else { return baseURL + path }
        return baseURL.replacingCharacters(in: range, with: "ws") + path
    }

    /// `_build_tts_request(opts, text=)`.
    public func ttsRequest(text: String = "") -> PyJSON {
        var prosody: PyJSON = .null
        if speed != nil || volume != nil || normalizeLoudness != nil {
            var fields: [(String, PyJSON)] = []
            if let speed { fields.append(("speed", .float(speed))) }
            if let volume { fields.append(("volume", .float(volume))) }
            if let normalizeLoudness { fields.append(("normalize_loudness", .bool(normalizeLoudness))) }
            prosody = .object(fields)
        }
        var request: [(String, PyJSON)] = [
            ("text", .string(text)),
            ("chunk_length", .int(chunkLength)),
            ("format", .string(outputFormat)),
            ("sample_rate", .int(sampleRate)),
            ("mp3_bitrate", .int(mp3Bitrate)),
            ("opus_bitrate", .int(opusBitrate)),
            ("references", .array([])),
            ("reference_id", voiceID.map(PyJSON.string) ?? .null),
            ("normalize", .bool(normalize)),
            ("latency", .string(latencyMode)),
            ("prosody", prosody),
            ("top_p", .float(topP)),
            ("temperature", .float(temperature)),
            ("features", .array(["quality-guard"])),
        ]
        if let maxNewTokens { request.append(("max_new_tokens", .int(maxNewTokens))) }
        if let minChunkLength { request.append(("min_chunk_length", .int(minChunkLength))) }
        if let conditionOnPreviousChunks { request.append(("condition_on_previous_chunks", .bool(conditionOnPreviousChunks))) }
        if let earlyStopThreshold { request.append(("early_stop_threshold", .float(earlyStopThreshold))) }
        return .object(request)
    }

    /// The audio the options ask for.
    public var encoding: AudioEncoding {
        switch outputFormat {
        case "pcm": .pcm16(sampleRate: sampleRate, channels: Self.numChannels)
        case "mp3": .mp3
        case "opus": .opus
        default: .wav
        }
    }
}

/// Fish Audio: whole clips over HTTP (`ChunkedStream`, MessagePack body) and lasting sessions over the live
/// WebSocket (`SynthesizeStream`). Fish gives no word times.
public struct FishAudioEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .fishAudio }
    /// Ours: one book sentence per request; Fish itself takes long texts.
    public var maxCharacters: Int { 2000 }

    /// The options every request starts from; the voice and model come from the `VoiceInfo`. MP3 is ours (the
    /// plugin's default is WAV), so cached clips stay small.
    public var options: FishAudioOptions
    public var pools: SocketPools

    public init(options: FishAudioOptions = try! FishAudioOptions(outputFormat: "mp3"), pools: SocketPools = .shared) {
        self.options = options
        self.pools = pools
    }

    func options(for voice: VoiceInfo) -> FishAudioOptions {
        var opts = options
        if !voice.voiceID.isEmpty { opts.voiceID = voice.voiceID }
        if !voice.model.isEmpty { opts.model = voice.model }
        if opts.model == "s1" { opts.normalizeLoudness = nil }
        return opts
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    // MARK: ChunkedStream

    /// The request `ChunkedStream._run` sends.
    public static func httpRequest(text: String, options: FishAudioOptions, apiKey: String, connectTimeout: Double) throws -> URLRequest {
        guard let url = URL(string: options.httpURL("/v1/tts")) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: ProviderHTTP.totalTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/msgpack", forHTTPHeaderField: "Content-Type")
        request.setValue(options.model, forHTTPHeaderField: "model")
        request.httpBody = MessagePack(options.ttsRequest(text: text)).packed()
        return request
    }

    /// `ChunkedStream._run`: the whole answer is the audio. Errors as upstream raises them.
    public static func chunked(text: String, options: FishAudioOptions, apiKey: String, transport: any HTTPTransport,
                               connectOptions: APIConnectOptions = .default) async throws -> Data {
        let request = try httpRequest(text: text, options: options, apiKey: apiKey, connectTimeout: connectOptions.timeout)
        do {
            let (data, _) = try await ProviderHTTP.send(request, transport: transport)
            return data
        } catch {
            switch error {
            case .timeout: throw APIError.timeout()
            case .response(let status, let message, let headers, _):
                var api = APIError.status(message, statusCode: status)
                api.retryAfter = headers["retry-after"].flatMap(retryAfterSeconds)
                throw api
            case .other(let cause): throw APIError.connection(cause: cause)
            }
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let opts = options(for: request.voice)
        let audio = try await ProviderErrors.mapped {
            try await Self.chunked(text: request.text, options: opts, apiKey: key, transport: transport)
        }
        var segment = SegmentAudio()
        segment.pieces = [audio]
        return ProviderClip.make(segment, encoding: opts.encoding, text: request.text)
    }

    // MARK: SynthesizeStream

    /// `USER_AGENT`, sent only with `ProviderIdentity.upstream`.
    public static let upstreamUserAgent = "livekit-plugins-fishaudio/\(ProviderIdentity.upstreamPluginVersion)"

    /// `_connect_ws`'s handshake. `User-Agent` names our app unless `ProviderIdentity` says otherwise.
    public static func socketRequest(options: FishAudioOptions, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: options.wsURL("/v1/tts/live")) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(ProviderIdentity.current == .upstream ? upstreamUserAgent : ProviderIdentity.appName,
                         forHTTPHeaderField: "User-Agent")
        request.setValue(options.model, forHTTPHeaderField: "model")
        return request
    }

    /// The frames `_run_ws`'s send task writes for the sentences of one run.
    public static func socketFrames(sentences: [String], options: FishAudioOptions) -> [Data] {
        var frames = [MessagePack(.object([("event", "start"), ("request", options.ttsRequest())])).packed()]
        for sentence in sentences where !sentence.isEmpty {
            frames.append(MessagePack(.object([("event", "text"), ("text", .string(sentence + " "))])).packed())
            frames.append(MessagePack(.object([("event", "flush")])).packed())
        }
        frames.append(MessagePack(.object([("event", "stop")])).packed())
        return frames
    }

    /// The default sentence tokenizer: `blingfire.SentenceTokenizer(min_sentence_len=1)`.
    public static let sentenceTokenizer = BlingfireSentenceTokenizer(minSentenceLength: 1)

    /// One run of `SynthesizeStream._run` on a socket: send the frames, read audio until `finish`.
    public static func run(text: String, options: FishAudioOptions, socket: any WebSocketConnection,
                           progress: RetryLoop.StreamAttempt,
                           timeout: Double = APIConnectOptions.default.timeout) async throws -> SegmentAudio {
        var audio = SegmentAudio()
        do {
            for frame in socketFrames(sentences: ProviderSessions.tokens(sentenceTokenizer, text), options: options) {
                try await socket.send(data: frame)
            }
            while true {
                let message: WebSocketMessage
                do {
                    message = try await socket.receive(timeout: timeout)
                } catch let closed as WebSocketClosed {
                    throw APIError.status("Fish Audio websocket connection closed unexpectedly",
                                          statusCode: closed.code == 0 ? -1 : closed.code,
                                          body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                }
                guard case .data(let bytes) = message else { continue }
                guard let data = try? MessagePack.unpack(bytes) else {
                    throw APIError.connection(cause: EngineError.badResponse("Not MessagePack."))
                }
                switch data["event"]?.stringValue {
                case "audio":
                    if let chunk = data["audio"], chunk.isTruthy, let bytes = chunk.dataValue {
                        audio.push(bytes, progress: progress, bytesPerSecond: nil)
                    }
                case "finish":
                    if data["reason"]?.stringValue == "error" {
                        throw APIError.status("Fish Audio TTS reported an error", statusCode: -1, body: data.pythonDescription)
                    }
                    return audio
                default:
                    break
                }
            }
        } catch let error as APIError {
            // `except APIStatusError: raise`; every other error becomes `APIConnectionError()`
            if error.statusCode != nil { throw error }
            throw APIError.connection(cause: error)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    func pool(_ opts: FishAudioOptions, key: String, credentials: Credentials, ws: any WebSocketTransport,
              options connect: APIConnectOptions) -> WebSocketPool {
        // the model is in the handshake, so it keys the pool, as upstream invalidates on a model change
        pools.pool(kind: kind, credentials: credentials, settings: opts.baseURL + "|" + opts.model, transport: ws,
                   options: connect, maxSessionDuration: 300, markRefreshedOnGet: true) {
            try Self.socketRequest(options: opts, apiKey: key)
        }
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        let pool = pool(base.options(for: voice), key: key, credentials: credentials, ws: ws, options: connect)
        return ProviderSessions.segments(pool: pool, options: connect) { socket, request, progress in
            let opts = base.options(for: request.voice)
            let audio = try await Self.run(text: request.text, options: opts, socket: socket, progress: progress, timeout: connect.timeout)
            return ProviderClip.make(audio, encoding: opts.encoding, text: request.text)
        }
    }

    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.close(kind: kind) }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? Self.key(credentials) else { return }
        await pool(options, key: key, credentials: credentials, ws: ws, options: .default).prewarm()
    }

    // MARK: Ours: key check and voices

    static func apiRequest(_ path: String, query: [(String, PyURLEncode.Value)] = [], options: FishAudioOptions,
                           key: String) throws -> URLRequest {
        let suffix = query.isEmpty ? "" : "?" + PyURLEncode.urlencode(query)
        guard let url = URL(string: options.httpURL(path) + suffix) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The account's API credit: cheap, and refused for a wrong key.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let key = try Self.key(credentials)
        let (data, _) = try await transport.checked(try Self.apiRequest("/wallet/self/api-credit", options: options, key: key))
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let credit = (object["credit"] as? String) ?? (object["credit"] as? NSNumber)?.stringValue {
            return ServiceStatus(ok: true, message: "Key works · credit \(credit)")
        }
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// The account's own voices, then the most used public ones.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let key = try Self.key(credentials)
        var result: [VoiceInfo] = []
        var seen = Set<String>()
        let pages: [[(String, PyURLEncode.Value)]] = [
            [("page_size", 100), ("page_number", 1), ("self", "true")],
            [("page_size", 100), ("page_number", 1), ("sort_by", "score")],
        ]
        for (index, query) in pages.enumerated() {
            let (data, _) = try await transport.checked(try Self.apiRequest("/model", query: query, options: options, key: key))
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = object["items"] as? [[String: Any]] else {
                throw EngineError.badResponse("The voice list was not understood.")
            }
            for item in items {
                guard let id = item["_id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
                if let type = item["type"] as? String, type != "tts" { continue }
                let languages = (item["languages"] as? [String] ?? []).filter { !$0.isEmpty }
                let title = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                let detail = index == 0 ? "Your voice" : (item["description"] as? String ?? "")
                result.append(VoiceInfo(engine: .fishAudio, voiceID: id, name: title, languages: languages,
                                        detail: String(detail.prefix(120)), model: options.model))
            }
        }
        if !seen.contains(FishAudioOptions.defaultVoiceID) {
            result.append(VoiceInfo(engine: .fishAudio, voiceID: FishAudioOptions.defaultVoiceID, name: "Default voice",
                                    languages: [], model: options.model))
        }
        return result
    }
}
