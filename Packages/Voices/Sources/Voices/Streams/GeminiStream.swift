// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-google/livekit/plugins/google/beta/gemini_tts.py.
// The request is the REST form of the plugin's `generate_content_stream` call. Expressive markup lowering is not ported.

import Foundation

/// The Gemini TTS plugin: one streamed `generateContent` request a turn, raw 24 kHz samples back.
public enum GeminiLiveKit {
    public static let models = ["gemini-2.5-flash-preview-tts", "gemini-2.5-pro-preview-tts", "gemini-3.1-flash-tts-preview",
                                "gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts"]
    /// `_STYLE_METADATA_MODELS`: substring-matched, so a dated build counts.
    public static let styleMetadataModels = ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts"]
    public static let voices = ["Zephyr", "Puck", "Charon", "Kore", "Fenrir", "Leda", "Orus", "Aoede", "Callirrhoe", "Autonoe",
                                "Enceladus", "Iapetus", "Umbriel", "Algieba", "Despina", "Erinome", "Algenib", "Rasalgethi",
                                "Laomedeia", "Achernar", "Alnilam", "Schedar", "Gacrux", "Pulcherrima", "Achird",
                                "Zubenelgenubi", "Vindemiatrix", "Sadachbia", "Sadaltager", "Sulafat"]
    public static let defaultModel = "gemini-3.1-flash-tts-preview"
    public static let defaultVoice = "Kore"
    public static let defaultSampleRate = 24000
    public static let numChannels = 1
    public static let defaultInstructions = "Say the text with a proper tone, don't omit or add any words"
    /// `_RESPONSE_FORMAT`: headerless PCM, asked for explicitly.
    public static let responseFormat: PyJSON = .object([("audio", .object([("mime_type", "AUDIO_L16")]))])

    /// `_styles_per_part`.
    public static func stylesPerPart(_ model: String) -> Bool { styleMetadataModels.contains { model.contains($0) } }

    /// Python's `ValueError`.
    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `_TTSOptions` as `TTS.__init__` fills it (the Vertex AI path is not ported: the app uses an API key).
    public struct Options: Sendable, Hashable {
        public var model: String
        public var voiceName: String
        public var instructions: String?
        /// Speaker name and voice, in the order given.
        public var speakers: [String: String]?
        public var speakerOrder: [String]
        public var speaker: String?

        /// `instructions`: nil when not given (the model's default applies), `.some(nil)` for upstream's `None`.
        public init(model: String = defaultModel, voiceName: String = defaultVoice, instructions: String?? = nil,
                    speakers: [(String, String)]? = nil, speaker: String? = nil) throws(InvalidOption) {
            if let speakers {
                // the API takes exactly two
                if speakers.count != 2 { throw InvalidOption(description: "`speakers` must name exactly 2 speakers, got \(speakers.count)") }
                guard let speaker else { throw InvalidOption(description: "`speaker` is required when `speakers` is set") }
                let names = speakers.map(\.0)
                if !names.contains(speaker) {
                    throw InvalidOption(description: "speaker \(PyString.repr(speaker)) is not one of the configured speakers: \(names.sorted().joined(separator: ", "))")
                }
                if !stylesPerPart(model) {
                    throw InvalidOption(description: "multi-speaker needs a model that takes per-part speech_metadata; \(PyString.repr(model)) does not")
                }
            }
            self.model = model
            self.voiceName = voiceName
            self.speakers = speakers.map { Dictionary($0, uniquingKeysWith: { a, _ in a }) }
            self.speakerOrder = speakers?.map(\.0) ?? []
            self.speaker = speaker
            // this family speaks anything left in a part's text, so the preamble would be read aloud
            switch instructions {
            case .some(let given): self.instructions = given
            case .none: self.instructions = stylesPerPart(model) ? nil : defaultInstructions
            }
        }
    }

    /// `_speech_config` in its REST form.
    public static func speechConfig(_ opts: Options) -> PyJSON {
        if let speakers = opts.speakers, !speakers.isEmpty {
            return .object([("multiSpeakerVoiceConfig", .object([("speakerVoiceConfigs", .array(opts.speakerOrder.map { name in
                .object([("speaker", .string(name)),
                         ("voiceConfig", .object([("prebuiltVoiceConfig", .object([("voiceName", .string(speakers[name] ?? ""))]))]))])
            }))]))])
        }
        return .object([("voiceConfig", .object([("prebuiltVoiceConfig", .object([("voiceName", .string(opts.voiceName))]))]))])
    }

    /// `ChunkedStream._styled_parts` for text without markers: one part, styled with the instructions and the
    /// speaker, or nil when it carries no style (the plain prompt says the same then).
    public static func styledParts(_ opts: Options, text: String) -> [PyJSON]? {
        guard stylesPerPart(opts.model) else { return nil }
        var parts: [PyJSON] = []
        let words = PyString.strip(text)
        if !words.isEmpty {
            var part: [(String, PyJSON)] = [("text", .string("\"\(words)\""))]
            var metadata: [(String, PyJSON)] = []
            if let instructions = opts.instructions, !instructions.isEmpty { metadata.append(("style", .string(instructions))) }
            // every turn of a multi-speaker request names its speaker
            if let speaker = opts.speaker, !speaker.isEmpty { metadata.append(("speaker", .string(speaker))) }
            if !metadata.isEmpty { part.append(("speech_metadata", .object(metadata))) }
            parts.append(.object(part))
        }
        if parts.isEmpty || !parts.contains(where: { $0.hasKey("speech_metadata") }) { return nil }
        return parts
    }

    /// The text `_run` sends: with instructions, `'{instructions}:\n"{text}"'`.
    public static func inputText(_ opts: Options, text: String) -> String {
        guard let instructions = opts.instructions else { return text }
        return "\(instructions):\n\"\(text)\""
    }

    /// The request body: the SDK's `contents` and `generationConfig`, with `extra_body` merged in (it replaces
    /// `contents` and merges into `generationConfig`).
    public static func requestBody(_ opts: Options, text: String) -> PyJSON {
        var generation: [(String, PyJSON)] = [("responseModalities", ["AUDIO"]), ("speechConfig", speechConfig(opts))]
        if stylesPerPart(opts.model) { generation.append(("response_format", responseFormat)) }
        let contents: PyJSON
        if let parts = styledParts(opts, text: text) {
            contents = [.object([("parts", .array(parts))])]
        } else {
            contents = [.object([("parts", [.object([("text", .string(inputText(opts, text: text)))])]), ("role", "user")])]
        }
        return .object([("contents", contents), ("generationConfig", .object(generation))])
    }

    public static let host = "generativelanguage.googleapis.com"

    public static func request(_ opts: Options, text: String, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: "https://\(host)/v1beta/models/\(opts.model):streamGenerateContent?alt=sse") else {
            throw APIError.connection("Invalid URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = requestBody(opts, text: text).data(.compact)
        return request
    }

    /// The audio of one streamed answer: `candidates[0].content.parts[].inline_data` with an audio type.
    public static func audio(in chunk: PyJSON) -> [Data] {
        guard let candidate = chunk["candidates"]?.arrayValue?.first, let parts = candidate["content"]?["parts"]?.arrayValue else { return [] }
        return parts.compactMap { part in
            guard let inline = part["inlineData"] ?? part["inline_data"],
                  let data = inline["data"]?.string, !data.isEmpty,
                  let mime = (inline["mimeType"] ?? inline["mime_type"])?.string, mime.hasPrefix("audio/") else { return nil }
            // mime type: audio/L16;codec=pcm;rate=24000
            return Data(base64Encoded: data)
        }
    }

    /// `ChunkedStream._run` with the SDK's errors mapped as the plugin maps them.
    public static func run(_ opts: Options, text: String, apiKey: String, http: any HTTPStreamTransport, output: SegmentOutput) async throws {
        let request = try request(opts, text: text, apiKey: apiKey)
        do {
            let (pieces, response) = try await http.stream(request)
            guard (200..<300).contains(response.statusCode) else {
                let body = (try? PyJSON.parse(try await collect(pieces))) ?? .null
                let error = body["error"] ?? .null
                let message = error["message"]?.string ?? "None"
                let status = error["status"]?.string ?? "None"
                let code = response.statusCode
                var mapped: APIError
                if (400..<500).contains(code) {
                    mapped = APIError.status("gemini tts: client error", statusCode: code, body: "\(message) \(status)",
                                             retryable: [429, 499].contains(code))
                } else if (500..<600).contains(code) {
                    mapped = APIError.status("gemini tts: server error", statusCode: code, body: "\(message) \(status)", retryable: true)
                } else {
                    mapped = APIError.status("gemini tts: api error", statusCode: code, body: "\(message) \(status)", retryable: true)
                }
                mapped.retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds)
                throw mapped
            }
            var events = ServerSentEvents()
            func handle(_ payloads: [String]) {
                for payload in payloads {
                    guard let chunk = try? PyJSON.parse(Data(payload.utf8)) else { continue }
                    for audio in audio(in: chunk) { output.push(audio) }
                }
            }
            for try await piece in pieces { handle(events.push(piece)) }
            handle(events.finish())
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection("gemini tts: error generating speech \(error.localizedDescription)", retryable: true, cause: error)
        }
    }
}

// MARK: Our engine

/// Gemini as a streaming engine: each sentence is one streamed request, its samples handed on as they come.
public struct GeminiStreamingEngine: StreamingEngine {
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep

    public init(http: any HTTPStreamTransport = URLSessionStreamTransport(), lookup: SegmentSession.Lookup? = nil,
                store: SegmentSession.Store? = nil, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep) {
        self.http = http
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
    }

    public var kind: EngineKind { .gemini }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    /// The voice's model, the HTTP engine's default when it has none; the model's own instructions default.
    public static func options(for voice: VoiceInfo) throws -> GeminiLiveKit.Options {
        try GeminiLiveKit.Options(model: voice.model.isEmpty ? GeminiEngine.defaultModel : voice.model,
                                  voiceName: voice.voiceID.isEmpty ? GeminiLiveKit.defaultVoice : voice.voiceID)
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        let stream = self.http
        return StreamedSegmentSession(
            options: options, maxInFlight: 2, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: .pcm16(sampleRate: GeminiLiveKit.defaultSampleRate, channels: 1),
                              progress: progress, emit: emit)
            },
            run: { segment, _, output in
                let opts = try Self.options(for: segment.request.voice)
                output.startSegment(segmentID: segment.id)
                try await GeminiLiveKit.run(opts, text: segment.text, apiKey: key, http: stream, output: output)
            })
    }
}
