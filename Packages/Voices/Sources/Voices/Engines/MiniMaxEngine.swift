// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-minimax/livekit/plugins/minimax/tts.py.
// The voice list, the key check, the language guess and the mapping to our errors are ours.

import Foundation

/// The options of the MiniMax plugin (`_TTSOptions`), checked by `_validate_options`.
public struct MiniMaxOptions: Sendable, Hashable {
    public static let defaultModel = "speech-02-turbo"
    public static let defaultVoiceID = "socialmedia_female_2_v1"
    public static let defaultBaseURL = "https://api-uw.minimax.io"
    /// `TTSModel`.
    public static let models = ["speech-2.8-hd", "speech-2.8-turbo", "speech-2.6-hd", "speech-2.6-turbo",
                                "speech-2.5-hd-preview", "speech-2.5-turbo-preview", "speech-02-hd", "speech-02-turbo",
                                "speech-01-hd", "speech-01-turbo"]

    public var baseURL: String
    public var model: String
    public var voiceID: String
    public var sampleRate: Int
    public var bitrate: Int
    public var emotion: String?
    public var speed: Double
    public var vol: Double
    public var pitch: Int
    public var textNormalization: Bool
    /// Upstream's `dict[str, list[str]]`, in insertion order.
    public var pronunciationDict: [(String, [String])]?
    public var languageBoost: String?
    public var intensity: Int?
    public var timbre: Int?
    public var audioFormat: String

    public init(model: String = defaultModel, voice: String = defaultVoiceID, emotion: String? = nil, speed: Double = 1.0,
                vol: Double = 1.0, pitch: Int = 0, textNormalization: Bool = false, audioFormat: String = "mp3",
                pronunciationDict: [(String, [String])]? = nil, intensity: Int? = nil, timbre: Int? = nil,
                languageBoost: String? = nil, sampleRate: Int = 24000, bitrate: Int = 128000,
                baseURL: String? = nil) throws(ProviderOptionError) {
        try Self.validate(model: model, emotion: emotion, speed: speed, intensity: intensity, timbre: timbre)
        self.model = model
        self.voiceID = voice
        self.baseURL = baseURL ?? Self.defaultBaseURL
        self.sampleRate = sampleRate
        self.emotion = emotion
        self.bitrate = bitrate
        self.speed = speed
        self.pitch = pitch
        self.vol = vol
        self.textNormalization = textNormalization
        self.timbre = timbre
        self.languageBoost = languageBoost
        self.pronunciationDict = pronunciationDict
        self.intensity = intensity
        self.audioFormat = audioFormat
    }

    /// `_validate_options`.
    public static func validate(model: String, emotion: String?, speed: Double, intensity: Int?, timbre: Int?) throws(ProviderOptionError) {
        if !(0.5 <= speed && speed <= 2.0) {
            throw ProviderOptionError("speed must be between 0.5 and 2.0, but got \(PyString.repr(speed))")
        }
        if let intensity, !(-100...100).contains(intensity) {
            throw ProviderOptionError("intensity must be between -100 and 100, but got \(intensity)")
        }
        if let timbre, !(-100...100).contains(timbre) {
            throw ProviderOptionError("timbre must be between -100 and 100, but got \(timbre)")
        }
        if emotion == "fluent" && !model.hasPrefix("speech-2.6") {
            throw ProviderOptionError("\"fluent\" emotion is only supported by speech-2.6-* models, but got model \"\(model)\". Please use speech-2.6-hd or speech-2.6-turbo.")
        }
    }

    /// `update_options`: the resulting values are checked first, so a rejected update changes nothing. A given
    /// `emotion` of `.some(nil)` clears it, as upstream's `emotion=None` does.
    public mutating func update(model: String? = nil, voice: String? = nil, emotion: String?? = nil, speed: Double? = nil,
                                vol: Double? = nil, pitch: Int? = nil, textNormalization: Bool? = nil,
                                audioFormat: String? = nil, intensity: Int? = nil, timbre: Int? = nil,
                                languageBoost: String?? = nil) throws(ProviderOptionError) {
        try Self.validate(model: model ?? self.model, emotion: emotion ?? self.emotion, speed: speed ?? self.speed,
                          intensity: intensity ?? self.intensity, timbre: timbre ?? self.timbre)
        if let model { self.model = model }
        if let voice { self.voiceID = voice }
        if let emotion { self.emotion = emotion }
        if let speed { self.speed = speed }
        if let vol { self.vol = vol }
        if let pitch { self.pitch = pitch }
        if let textNormalization { self.textNormalization = textNormalization }
        if let audioFormat { self.audioFormat = audioFormat }
        if let intensity { self.intensity = intensity }
        if let timbre { self.timbre = timbre }
        if let languageBoost { self.languageBoost = languageBoost }
    }

    public static func == (lhs: MiniMaxOptions, rhs: MiniMaxOptions) -> Bool { PyJSON.object(lhs.minimaxOptions()) == PyJSON.object(rhs.minimaxOptions()) && lhs.baseURL == rhs.baseURL }
    public func hash(into hasher: inout Hasher) { hasher.combine(PyJSON.object(minimaxOptions())); hasher.combine(baseURL) }

    /// `_to_minimax_options(opts)`.
    public func minimaxOptions() -> [(String, PyJSON)] {
        var voiceSetting: [(String, PyJSON)] = [
            ("voice_id", .string(voiceID)),
            ("speed", .float(speed)),
            ("vol", .float(vol)),
            ("pitch", .int(pitch)),
        ]
        if let emotion { voiceSetting.append(("emotion", .string(emotion))) }
        var config: [(String, PyJSON)] = [
            ("model", .string(model)),
            ("voice_setting", .object(voiceSetting)),
            ("audio_setting", .object([
                ("sample_rate", .int(sampleRate)),
                ("bitrate", .int(bitrate)),
                ("format", .string(audioFormat)),
                ("channel", 1),
            ])),
            ("text_normalization", .bool(textNormalization)),
        ]
        if let languageBoost { config.append(("language_boost", .string(languageBoost))) }
        if let pronunciationDict, !pronunciationDict.isEmpty {
            config.append(("pronunciation_dict", .object(pronunciationDict.map { ($0.0, .array($0.1.map(PyJSON.string))) })))
        }
        var voiceModify: [(String, PyJSON)] = []
        if let intensity { voiceModify.append(("intensity", .int(intensity))) }
        if let timbre { voiceModify.append(("timbre", .int(timbre))) }
        if !voiceModify.isEmpty { config.append(("voice_modify", .object(voiceModify))) }
        return config
    }

    /// The body `ChunkedStream._run` posts: the options, then `text`, `stream` and `stream_options`.
    public func chunkedBody(text: String) -> PyJSON {
        .object(minimaxOptions() + [
            ("text", .string(text)),
            ("stream", true),
            ("stream_options", .object([("exclude_aggregated_audio", true)])),
        ])
    }

    /// `_connect_ws`'s address: "http" becomes "ws" once, then the path.
    public var socketURL: String {
        var url = baseURL
        if url.hasPrefix("http"), let range = url.range(of: "http") { url = url.replacingCharacters(in: range, with: "ws") }
        return url + "/ws/v1/t2a_v2"
    }

    public var encoding: AudioEncoding {
        switch audioFormat {
        case "pcm": .pcm16(sampleRate: sampleRate, channels: 1)
        case "flac": .flac
        case "wav": .wav
        default: .mp3
        }
    }
}

/// MiniMax: whole clips over the streaming HTTP endpoint (`ChunkedStream`, hex audio in `data:` lines) and
/// sessions over the WebSocket (`SynthesizeStream`, one socket per run as upstream). No word times.
public struct MiniMaxEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .miniMax }
    /// Ours: one book sentence per request.
    public var maxCharacters: Int { 3000 }

    public var options: MiniMaxOptions

    public init(options: MiniMaxOptions = try! MiniMaxOptions()) {
        self.options = options
    }

    /// The voice and model from the `VoiceInfo`, the host from the credentials' address.
    func options(for voice: VoiceInfo, credentials: Credentials) -> MiniMaxOptions {
        var opts = options
        if !voice.voiceID.isEmpty { opts.voiceID = voice.voiceID }
        if !voice.model.isEmpty { opts.model = voice.model }
        let address = credentials.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty { opts.baseURL = address.hasSuffix("/") ? String(address.dropLast()) : address }
        return opts
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    // MARK: ChunkedStream

    public static func httpRequest(text: String, options: MiniMaxOptions, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: options.baseURL + "/v1/t2a_v2") else { throw EngineError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: ProviderHTTP.totalTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // aiohttp's `json=` sets the content type
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = options.chunkedBody(text: text).data(.python)
        return request
    }

    /// `ChunkedStream._run`, errors as upstream raises them. Blank text gives no audio.
    public static func chunked(text: String, options: MiniMaxOptions, apiKey: String, transport: any HTTPTransport,
                               connectOptions: APIConnectOptions = .default) async throws -> Data {
        if PyString.strip(text).isEmpty { return Data() }
        let request = try httpRequest(text: text, options: options, apiKey: apiKey)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await ProviderHTTP.send(request, transport: transport)
        } catch {
            switch error {
            case .timeout:
                throw APIError.timeout("TTS synthesis timed out after \(PyString.repr(connectOptions.timeout))s")
            case .response(let status, let message, let headers, _):
                var api = APIError.status("HTTP \(status): \(message)", statusCode: status)
                api.retryAfter = headers["retry-after"].flatMap(retryAfterSeconds)
                throw api
            case .other(let cause):
                throw APIError.connection("Connection failed: \(PyCompat.describe(cause))", cause: cause)
            }
        }
        do {
            return try parseChunked(data, response: response)
        } catch let error as APIError where error.isConnectionError {
            throw error
        } catch {
            // `except Exception` wraps everything raised while reading, the MiniMax error too
            throw APIError.connection("Connection failed: \(PyCompat.describe(error))", cause: error)
        }
    }

    /// Reads the `data:` lines of a `/v1/t2a_v2` stream.
    public static func parseChunked(_ data: Data, response: HTTPURLResponse) throws -> Data {
        let traceID = response.value(forHTTPHeaderField: "Trace-Id").flatMap { $0.isEmpty ? nil : $0 }
            ?? response.value(forHTTPHeaderField: "X-Trace-Id").flatMap { $0.isEmpty ? nil : $0 }
            ?? LiveKitTokenizer.shortUUID()
        var audio = Data()
        for chunk in ProviderHTTP.lines(data) {
            guard let decoded = String(data: chunk, encoding: .utf8) else {
                throw EngineError.badResponse("'utf-8' codec can't decode bytes")
            }
            let line = PyString.strip(decoded)
            if line.isEmpty { continue }
            guard line.hasPrefix("data:") else { continue }
            let event = try PyCompat.loads(String(line.unicodeScalars.dropFirst(5)))
            let bodyTraceID = event["trace_id"].flatMap { $0.pyTruthy ? $0.string : nil }
            if let hex = event.pyGet("data", "audio"), hex.pyTruthy, let text = hex.string {
                audio.append(try PyCompat.fromHex(text))
            } else {
                let status = event.pyGet("base_resp", "status_code")?.pyInt ?? 0
                if status != 0 {
                    let message = event.pyGet("base_resp", "status_msg")?.string ?? "Unknown error"
                    let errorTraceID = bodyTraceID ?? traceID
                    throw APIError.status("MiniMax error [\(status)]: \(message) (trace_id: \(errorTraceID))",
                                          requestID: errorTraceID, body: PyCompat.repr(event))
                }
            }
        }
        return audio
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let opts = options(for: request.voice, credentials: credentials)
        let audio = try await ProviderErrors.mapped {
            try await Self.chunked(text: request.text, options: opts, apiKey: key, transport: transport)
        }
        var segment = SegmentAudio()
        if !audio.isEmpty { segment.pieces = [audio] }
        return ProviderClip.make(segment, encoding: opts.encoding, text: request.text)
    }

    // MARK: SynthesizeStream

    public static let sentenceTokenizer = BlingfireSentenceTokenizer()

    public static func socketRequest(options: MiniMaxOptions, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: options.socketURL) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// `task_start`: the options with `event` added last.
    public static func taskStart(_ options: MiniMaxOptions) -> String {
        PyJSON.object(options.minimaxOptions() + [("event", "task_start")]).encoded()
    }

    public static func taskContinue(_ token: String) -> String {
        PyJSON.object([("event", "task_continue"), ("text", .string(token))]).encoded()
    }

    public static let taskFinish = PyJSON.object([("event", "task_finish")]).encoded()

    /// One run of `SynthesizeStream._run`: connect, `task_start`, wait for `task_started`, send the sentences and
    /// `task_finish`, read audio until `task_finished`. Every failure but a refused or timed-out handshake becomes
    /// `APIConnectionError("WebSocket connection failed: …")`, as upstream's last `except Exception` does.
    public static func run(text: String, options: MiniMaxOptions, apiKey: String, ws: any WebSocketTransport,
                           connectOptions: APIConnectOptions, progress: RetryLoop.StreamAttempt) async throws -> SegmentAudio {
        let traceID = LiveKitTokenizer.shortUUID()
        let socket: any WebSocketConnection
        do {
            var request = try socketRequest(options: options, apiKey: apiKey)
            request.timeoutInterval = connectOptions.timeout
            socket = try await ws.connect(request)
        } catch let error as APIError {
            if let status = error.statusCode {
                throw APIError.status("WebSocket HTTP \(status): Invalid response status (trace_id: \(traceID))",
                                      statusCode: status, requestID: traceID)
            }
            if error.kind == .timeout {
                throw APIError.timeout("WebSocket TTS synthesis timed out after \(PyString.repr(connectOptions.timeout))s (trace_id: \(traceID))")
            }
            throw APIError.connection("WebSocket connection failed: \(PyCompat.describe(error)) (trace_id: \(traceID))", cause: error)
        }
        defer { Task { await socket.close() } }
        var audio = SegmentAudio()
        var current = traceID
        do {
            try await socket.send(text: taskStart(options))
            var started = false
            let deadline = ContinuousClock.now + .seconds(connectOptions.timeout)
            var finishedInput = false
            while true {
                let message: WebSocketMessage
                do {
                    if !started {
                        let remaining = deadline - ContinuousClock.now
                        guard remaining > .zero else { throw APIError.timeout("task_start timed out") }
                        message = try await ProviderTimeout.run(remaining) { try await socket.receive() }
                    } else {
                        message = try await socket.receive(timeout: connectOptions.timeout)
                    }
                } catch let closed as WebSocketClosed {
                    throw APIError.status("MiniMax connection closed unexpectedly (trace_id: \(current))",
                                          statusCode: closed.code == 0 ? -1 : closed.code, requestID: current,
                                          body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                } catch is ProviderTimeout {
                    throw APIError.timeout("task_start timed out")
                }
                guard let textMessage = ProviderSessions.text(message) else { continue }
                let data = try PyCompat.loads(textMessage)
                let messageTraceID = data["trace_id"].flatMap { $0.pyTruthy ? $0.string : nil }
                    ?? data.pyGet("base_resp", "trace_id").flatMap { $0.pyTruthy ? $0.string : nil }
                if let messageTraceID, messageTraceID != current { current = messageTraceID }
                let status = data.pyGet("base_resp", "status_code")?.pyInt ?? 0
                if status != 0 {
                    let statusMessage = data.pyGet("base_resp", "status_msg")?.string ?? "Unknown error"
                    let errorTraceID = messageTraceID ?? current
                    throw APIError.status("MiniMax error [\(status)]: \(statusMessage) (trace_id: \(errorTraceID))",
                                          statusCode: status, requestID: errorTraceID, body: PyCompat.repr(data))
                }
                switch data["event"]?.string {
                case "task_started":
                    started = true
                    if !finishedInput {
                        for token in ProviderSessions.tokens(sentenceTokenizer, text) {
                            try await socket.send(text: taskContinue(token))
                        }
                        try await socket.send(text: taskFinish)
                        finishedInput = true
                    }
                case "task_continued":
                    if let hex = data.pyGet("data", "audio"), hex.pyTruthy, let value = hex.string {
                        audio.push(try PyCompat.fromHex(value), progress: progress, bytesPerSecond: nil)
                    }
                case "task_finished":
                    return audio
                case "task_failed":
                    throw APIError("MiniMax returned task failed (trace_id: \(current))")
                default:
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection("WebSocket connection failed: \(PyCompat.describe(error)) (trace_id: \(traceID))", cause: error)
        }
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        return ProviderSessions.segments(options: connect) { request, progress in
            let opts = base.options(for: request.voice, credentials: credentials)
            let audio = try await Self.run(text: request.text, options: opts, apiKey: key, ws: ws, connectOptions: connect, progress: progress)
            return ProviderClip.make(audio, encoding: opts.encoding, text: request.text)
        }
    }

    // MARK: Ours: key check, voices

    func voiceRequest(_ credentials: Credentials) throws -> URLRequest {
        let key = try Self.key(credentials)
        let opts = options(for: VoiceInfo(engine: .miniMax, voiceID: "", name: "", languages: []), credentials: credentials)
        guard let url = URL(string: opts.baseURL + "/v1/get_voice") else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = PyJSON.object([("voice_type", "all")]).data()
        return request
    }

    /// MiniMax answers a wrong key with status 200 and a `base_resp` error.
    static func voiceAnswer(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.badResponse("The voice list was not understood.")
        }
        if let base = object["base_resp"] as? [String: Any], let code = (base["status_code"] as? NSNumber)?.intValue, code != 0 {
            let message = base["status_msg"] as? String ?? ""
            if code == 1004 || code == 2049 { throw EngineError.unauthorized(message) }
            if code == 1002 || code == 1039 { throw EngineError.rateLimited(nil) }
            throw EngineError.service(code, message)
        }
        return object
    }

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let (data, _) = try await transport.checked(try voiceRequest(credentials))
        _ = try Self.voiceAnswer(data)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let (data, _) = try await transport.checked(try voiceRequest(credentials))
        let object = try Self.voiceAnswer(data)
        var result: [VoiceInfo] = []
        for (group, own) in [("system_voice", false), ("voice_cloning", true), ("voice_generation", true)] {
            for item in object[group] as? [[String: Any]] ?? [] {
                guard let id = item["voice_id"] as? String, !id.isEmpty else { continue }
                let name = (item["voice_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                let description = (item["description"] as? [String])?.joined(separator: " ") ?? (item["description"] as? String ?? "")
                let detail = own ? "Your voice" : description
                result.append(VoiceInfo(engine: .miniMax, voiceID: id, name: name, languages: Self.languages(ofVoice: id),
                                        detail: String(detail.prefix(120)), model: options.model))
            }
        }
        return result
    }

    /// Ours: system voice ids start with the language's English name ("English_WiseScholar",
    /// "japanese_male_…"); others speak many languages.
    static func languages(ofVoice id: String) -> [String] {
        let head = String(id.prefix { $0 != "_" }).lowercased()
        if let code = LiveKitLanguageCode.languageNamesToCode[head] { return [code] }
        switch head {
        case "chinese", "cantonese": return ["zh"]
        default: return []
        }
    }
}
