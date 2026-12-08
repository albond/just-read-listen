// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notices: Copyright 2023 LiveKit, Inc.; Copyright 2024 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-speechify/livekit/plugins/speechify/tts.py and models.py.
// The request bodies and answers follow the `speechify-api` SDK's public source. The key check and the mapping to our
// errors are ours.

import Foundation

/// The options of the Speechify plugin (`_TTSOptions`). A nil value is upstream's `NOT_GIVEN`.
public struct SpeechifyOptions: Sendable, Hashable {
    public static let defaultVoiceID = "dominic_32"
    public static let defaultModel = "simba-3.2"
    public static let sampleRate = 24000
    public static let numChannels = 1
    public static let audioFormat = "pcm"
    /// `SpeechifyEnvironment.DEFAULT`.
    public static let defaultBaseURL = "https://api.speechify.ai"
    public static let callerHeader = "Speechify-Caller"
    public static let callerVersionHeader = "Speechify-Caller-Version"
    /// `TTSModels`.
    public static let models = ["simba-english", "simba-multilingual", "simba-3.0", "simba-3.2", "simba-3.5"]
    static let legacyModels = ["simba-english", "simba-multilingual"]

    public var voiceID: String
    public var model: String?
    public var language: String?
    public var loudnessNormalization: Bool?
    public var textNormalization: Bool?
    public var baseURL: String

    public init(voiceID: String = defaultVoiceID, model: String? = defaultModel, language: String? = nil,
                loudnessNormalization: Bool? = nil, textNormalization: Bool? = nil, baseURL: String = defaultBaseURL) {
        self.voiceID = voiceID
        self.model = model
        self.language = language
        self.loudnessNormalization = loudnessNormalization
        self.textNormalization = textNormalization
        self.baseURL = baseURL
    }

    /// `_supports_streaming_marks(model)`: every model but the two legacy ones; no model means the server's
    /// default, which streams.
    public static func supportsStreamingMarks(_ model: String?) -> Bool {
        guard let model else { return true }
        return !legacyModels.contains(model)
    }

    private var requestOptions: PyJSON? {
        var options: [(String, PyJSON)] = []
        if let loudnessNormalization { options.append(("loudness_normalization", .bool(loudnessNormalization))) }
        if let textNormalization { options.append(("text_normalization", .bool(textNormalization))) }
        return options.isEmpty ? nil : .object(options)
    }

    /// `_request_kwargs(text, opts)` as the SDK's `audio.speech` writes it: `audio_format`, `input`, `language`,
    /// `model`, `options`, `voice_id`, leaving out what is not given.
    public func speechBody(text: String) -> PyJSON {
        var body: [(String, PyJSON)] = [("audio_format", .string(Self.audioFormat)), ("input", .string(text))]
        if let language { body.append(("language", .string(language))) }
        if let model { body.append(("model", .string(model))) }
        if let requestOptions { body.append(("options", requestOptions)) }
        body.append(("voice_id", .string(voiceID)))
        return .object(body)
    }

    /// `_stream_request_kwargs(text, opts)` as the SDK's `audio.stream_with_timestamps` writes it: `input`,
    /// `language`, `model`, `options`, `output_format`, `voice_id`.
    public func streamBody(text: String) -> PyJSON {
        var body: [(String, PyJSON)] = [("input", .string(text))]
        if let language { body.append(("language", .string(language))) }
        if let model { body.append(("model", .string(model))) }
        if let requestOptions { body.append(("options", requestOptions)) }
        body.append(("output_format", .string("pcm_\(Self.sampleRate)")))
        body.append(("voice_id", .string(voiceID)))
        return .object(body)
    }
}

/// Speechify: raw 24 kHz PCM with the time of each word, streamed as server-sent events.
public struct SpeechifyEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .speechify }
    /// Ours: one book sentence per request.
    public var maxCharacters: Int { 2000 }

    public var options: SpeechifyOptions

    public init(options: SpeechifyOptions = SpeechifyOptions()) {
        self.options = options
    }

    func options(for voice: VoiceInfo, language: String) -> SpeechifyOptions {
        var opts = options
        if !voice.voiceID.isEmpty { opts.voiceID = voice.voiceID }
        if !voice.model.isEmpty { opts.model = voice.model }
        return opts
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    /// A request as the SDK's client sends it: bearer token, JSON body, `timeout_in_seconds` of
    /// `int(conn_options.timeout)`. The SDK's own `X-Fern-*` headers are not sent. The plugin's caller headers go
    /// only with `ProviderIdentity.upstream`.
    public static func request(path: String, body: PyJSON?, options: SpeechifyOptions, apiKey: String,
                               timeout: Double, method: String = "POST") throws -> URLRequest {
        guard let url = URL(string: options.baseURL + "/" + path) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: Double(Int(timeout)))
        request.httpMethod = method
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.data(.compact)
        }
        if ProviderIdentity.current == .upstream {
            request.setValue("livekit", forHTTPHeaderField: SpeechifyOptions.callerHeader)
            request.setValue(ProviderIdentity.upstreamPluginVersion, forHTTPHeaderField: SpeechifyOptions.callerVersionHeader)
        }
        return request
    }

    /// `_marks_to_timed(chunks, offset)`: chunks without a value or a start are skipped; times are milliseconds.
    public static func marksToTimed(_ chunks: [PyJSON], offset: Double) -> [TimedString] {
        chunks.compactMap { chunk in
            guard let value = chunk["value"]?.string, let start = chunk["start_time"]?.double else { return nil }
            let end = chunk["end_time"]?.double
            return TimedString(text: value, startTime: start / 1000 + offset, endTime: end.map { $0 / 1000 + offset })
        }
    }

    /// `_timed_transcript(speech_marks, offset)`.
    public static func timedTranscript(_ speechMarks: PyJSON?, offset: Double) -> [TimedString] {
        guard let chunks = speechMarks?["chunks"]?.arrayValue, !chunks.isEmpty else { return [] }
        return marksToTimed(chunks, offset: offset)
    }

    /// `_raise_from(e)` for an error status: the SDK's `ApiError` carries the parsed JSON body (or the text when it
    /// is not JSON), and upstream uses `str(e.body)` as the message.
    static func statusError(status: Int, body: Data, headers: [String: String]) -> APIError {
        let message: String
        if body.isEmpty {
            message = "Speechify API error"
        } else if let parsed = try? PyJSON.parse(body) {
            message = parsed.string ?? PyCompat.repr(parsed)
        } else {
            message = String(decoding: body, as: UTF8.self)
        }
        var error = APIError.status(message, statusCode: status == 0 ? -1 : status)
        error.retryAfter = headers["retry-after"].flatMap(retryAfterSeconds)
        return error
    }

    static func send(_ request: URLRequest, transport: any HTTPTransport) async throws -> Data {
        do {
            return try await ProviderHTTP.send(request, transport: transport).0
        } catch {
            switch error {
            case .timeout: throw APIError.timeout()
            case .response(let status, _, let headers, let body): throw statusError(status: status, body: body, headers: headers)
            case .other(let cause): throw APIError.connection(cause: cause)
            }
        }
    }

    /// `_synthesize_text`: the audio (raw PCM) and the words, shifted by `offset` seconds.
    public static func synthesizeText(_ text: String, options: SpeechifyOptions, apiKey: String, transport: any HTTPTransport,
                                      connectOptions: APIConnectOptions = .default, offset: Double) async throws -> SegmentAudio {
        var result = SegmentAudio()
        if !SpeechifyOptions.supportsStreamingMarks(options.model) {
            let request = try request(path: "v1/audio/speech", body: options.speechBody(text: text), options: options,
                                      apiKey: apiKey, timeout: connectOptions.timeout)
            let data = try await send(request, transport: transport)
            guard let answer = try? PyJSON.parse(data), let audioText = answer["audio_data"]?.string else {
                throw EngineError.badResponse("The speech answer was not understood.")
            }
            result.words = timedTranscript(answer["speech_marks"], offset: offset)
            let audio = try PyCompat.b64decode(audioText)
            if !audio.isEmpty { result.pieces = [audio] }
            return result
        }
        let request = try request(path: "v1/audio/stream/with-timestamps", body: options.streamBody(text: text),
                                  options: options, apiKey: apiKey, timeout: connectOptions.timeout)
        let data = try await send(request, transport: transport)
        var events = ServerSentEvents()
        for payload in events.push(data) + events.finish() where !payload.isEmpty {
            // the SDK logs an event it cannot read and goes on
            guard let event = try? PyJSON.parse(Data(payload.utf8)) else { continue }
            switch event["type"]?.string {
            case "speech.chunk":
                if let audioText = event["audio"]?.string, !audioText.isEmpty {
                    let audio = try PyCompat.b64decode(audioText)
                    if !audio.isEmpty { result.pieces.append(audio) }
                }
                if let marks = event["speech_marks"]?.arrayValue, !marks.isEmpty {
                    result.words += marksToTimed(marks, offset: offset)
                }
            case "speech.error":
                throw APIError.status(event.pyGet("error", "message")?.string ?? "", statusCode: -1,
                                      requestID: event["request_id"]?.string)
            default:
                break
            }
        }
        return result
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let opts = options(for: request.voice, language: request.language)
        let audio = try await ProviderErrors.mapped {
            try await Self.synthesizeText(request.text, options: opts, apiKey: key, transport: transport, offset: 0)
        }
        return ProviderClip.make(audio, encoding: .pcm16(sampleRate: SpeechifyOptions.sampleRate, channels: 1), text: request.text)
    }

    // MARK: SynthesizeStream

    /// `tokenize.basic.SentenceTokenizer()`, the plugin's default.
    public static let sentenceTokenizer = BasicSentenceTokenizer()

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: true)
    }

    /// `SynthesizeStream._run` for one segment: one request per sentence of the segment, each sentence's words
    /// shifted by the audio before it (`bytes / (2 * SAMPLE_RATE * NUM_CHANNELS)`).
    public static func run(text: String, options: SpeechifyOptions, apiKey: String, transport: any HTTPTransport,
                           connectOptions: APIConnectOptions, progress: RetryLoop.StreamAttempt) async throws -> SegmentAudio {
        var result = SegmentAudio()
        var offset = 0.0
        for token in ProviderSessions.tokens(sentenceTokenizer, text) {
            let sentence = PyString.strip(token)
            if sentence.isEmpty { continue }
            let part = try await synthesizeText(sentence, options: options, apiKey: apiKey, transport: transport,
                                                connectOptions: connectOptions, offset: offset)
            for piece in part.pieces {
                result.push(piece, progress: progress,
                            bytesPerSecond: Double(2 * SpeechifyOptions.sampleRate * SpeechifyOptions.numChannels))
            }
            result.words += part.words
            offset += Double(part.bytes) / Double(2 * SpeechifyOptions.sampleRate * SpeechifyOptions.numChannels)
        }
        return result
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        return ProviderSessions.segments(options: connect) { request, progress in
            let opts = base.options(for: request.voice, language: request.language)
            let audio = try await Self.run(text: request.text, options: opts, apiKey: key, transport: http,
                                           connectOptions: connect, progress: progress)
            return ProviderClip.make(audio, encoding: .pcm16(sampleRate: SpeechifyOptions.sampleRate, channels: 1), text: request.text)
        }
    }

    // MARK: Voices

    /// `list_voices()`: every page of `GET v1/voices`, following `next_cursor` until it is empty.
    public func voicePages(_ credentials: Credentials, transport: any HTTPTransport, limitPages: Int = 50) async throws -> [PyJSON] {
        let key = try Self.key(credentials)
        var voices: [PyJSON] = []
        var cursor: String?
        for _ in 0..<limitPages {
            let path = "v1/voices" + (cursor.map { "?" + PyURLEncode.urlencode([("cursor", .string($0))]) } ?? "")
            let request = try Self.request(path: path, body: nil, options: options, apiKey: key,
                                           timeout: APIConnectOptions.default.timeout, method: "GET")
            let data = try await ProviderErrors.mapped { try await Self.send(request, transport: transport) }
            guard let page = try? PyJSON.parse(data) else { throw EngineError.badResponse("The voice list was not understood.") }
            // before the 2026-07-16 API version the answer was the bare list
            if let list = page.arrayValue { return voices + list }
            voices += page["voices"]?.arrayValue ?? []
            guard let next = page["next_cursor"]?.string, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return voices
    }

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        _ = try await voicePages(credentials, transport: transport, limitPages: 1)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        try await voicePages(credentials, transport: transport).compactMap(Self.voice)
    }

    /// `_voice_from_sdk`, as a `VoiceInfo`: the model is the plugin's default when the voice serves it, else the
    /// voice's newest.
    static func voice(_ item: PyJSON) -> VoiceInfo? {
        guard let id = item["id"]?.string, !id.isEmpty else { return nil }
        let models = item["models"]?.arrayValue ?? []
        let names = models.compactMap { $0["name"]?.string }
        var languages: [String] = []
        for model in models {
            for language in model["languages"]?.arrayValue ?? [] {
                if let locale = language["locale"]?.string, !locale.isEmpty, !languages.contains(locale) { languages.append(locale) }
            }
        }
        if languages.isEmpty, let locale = item["locale"]?.string, !locale.isEmpty { languages = [locale] }
        let gender = item["gender"]?.string.map { $0 == "not_specified" ? "neutral" : $0 } ?? ""
        let personal = item["type"]?.string == "personal"
        let detail = [gender.capitalized, personal ? "Your voice" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let model = names.contains(SpeechifyOptions.defaultModel) || names.isEmpty ? SpeechifyOptions.defaultModel : names.last!
        let name = item["display_name"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? id
        return VoiceInfo(engine: .speechify, voiceID: id, name: name, languages: languages, detail: detail,
                         preview: (item["preview_audio"]?.string).flatMap(URL.init(string:)), model: model, timings: true)
    }
}
