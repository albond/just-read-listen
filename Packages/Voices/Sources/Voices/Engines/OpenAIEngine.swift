// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-openai/livekit/plugins/openai/tts.py (TTS, ChunkedStream._run) and
// models.py (TTSModels, TTSVoices). The key check and the voice list are ours.

import Foundation

/// OpenAI text to speech (`POST /v1/audio/speech`), and any server that speaks the same API at the address in
/// the credentials. The answer is read by its `Content-Type`: server-sent events of base64 audio, or the audio
/// bytes themselves from a compatible server that ignored `stream_format`.
public struct OpenAIEngine: CloudEngine {
    public static let sampleRate = 24000
    public static let defaultModel = "gpt-4o-mini-tts"
    public static let defaultVoice = "ash"
    /// `openai.utils.get_base_url`.
    public static let defaultBaseURL = "https://api.openai.com/v1"
    /// Models that use the audio stream format (character-based billing): `sse` is not supported for them.
    public static let audioStreamModels: Set<String> = ["tts-1", "tts-1-hd"]
    public static let sseContentType = "text/event-stream"
    /// Content types the decoder knows, as upstream's `DECODABLE_CONTENT_TYPES`.
    public static let decodableContentTypes: Set<String> = [
        "audio/mpeg", "audio/mp3", "audio/x-mpeg", "audio/aac", "audio/x-aac", "audio/flac", "audio/x-flac",
        "audio/wav", "audio/wave", "audio/x-wav", "audio/opus", "audio/ogg", "audio/webm", "audio/mp4", "audio/pcm",
    ]
    /// `TTSModels`.
    public static let models = ["tts-1", "tts-1-hd", "gpt-4o-mini-tts"]
    /// `TTSVoices`.
    public static let voiceNames = ["alloy", "ash", "ballad", "coral", "echo", "fable", "onyx", "nova", "sage", "shimmer"]
    /// Ours: the voices OpenAI's documentation lists for `tts-1` and `tts-1-hd` (all but "ballad").
    public static let classicVoiceNames = ["alloy", "ash", "coral", "echo", "fable", "onyx", "nova", "sage", "shimmer"]

    public var kind: EngineKind { .openAI }
    /// The API's limit on `input` (not from LiveKit).
    public var maxCharacters: Int { 4096 }

    public var speed: Double
    public var instructions: String?
    /// `mp3`, `opus`, `aac`, `flac`, `wav` or `pcm`; upstream's default is mp3.
    public var responseFormat: String

    public init(speed: Double = 1.0, instructions: String? = nil, responseFormat: String = "mp3") {
        self.speed = speed
        self.instructions = instructions
        self.responseFormat = responseFormat
    }

    /// Ours: lists the models, which needs a working key and costs nothing.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        var request = URLRequest(url: try url(credentials, path: "/models"))
        request.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// Ours: OpenAI has no voice list, so the plugin's voices are given for each model. They speak many languages.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        // a voice list only for a set-up service, as every engine
        _ = try ProviderPort.key(credentials)
        var result: [VoiceInfo] = []
        for name in Self.voiceNames {
            result.append(VoiceInfo(engine: .openAI, voiceID: name, name: name.capitalized, languages: [],
                                    detail: "GPT-4o mini TTS", model: Self.defaultModel))
        }
        for (model, detail) in [("tts-1-hd", "TTS-1 HD"), ("tts-1", "TTS-1")] {
            for name in Self.classicVoiceNames {
                result.append(VoiceInfo(engine: .openAI, voiceID: name, name: name.capitalized, languages: [],
                                        detail: detail, model: model))
            }
        }
        return result
    }

    /// The request `client.audio.speech.with_streaming_response.create(...)` sends.
    public func request(_ request: SynthesisRequest, credentials: Credentials) throws -> URLRequest {
        let model = request.voice.model.isEmpty ? Self.defaultModel : request.voice.model
        let voice = request.voice.voiceID.isEmpty ? Self.defaultVoice : request.voice.voiceID
        var urlRequest = URLRequest(url: try url(credentials, path: "/audio/speech"))
        urlRequest.httpMethod = "POST"
        // httpx.Timeout(30, connect=conn_options.timeout): the read timeout
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = Self.body(input: request.text, model: model, voice: voice, responseFormat: responseFormat,
                                        speed: speed, instructions: instructions).data(.compact)
        return urlRequest
    }

    /// The JSON body in the SDK's order (`input`, `model`, `voice`, `instructions`, `response_format`, `speed`,
    /// `stream_format`); `instructions` is left out when there are none (`openai.omit`). The SDK sends it
    /// through httpx, which writes compact JSON without escaping non-ASCII characters.
    public static func body(input: String, model: String, voice: String, responseFormat: String, speed: Double,
                            instructions: String?) -> PyJSON {
        var pairs: [(String, PyJSON)] = [("input", .string(input)), ("model", .string(model)), ("voice", .string(voice))]
        if let instructions, !instructions.isEmpty { pairs.append(("instructions", .string(instructions))) }
        pairs.append(("response_format", .string(responseFormat)))
        pairs.append(("speed", .float(speed)))
        // `sse` is not supported for tts-1/tts-1-hd (character-based billing)
        pairs.append(("stream_format", .string(audioStreamModels.contains(model) ? "audio" : "sse")))
        return .object(pairs)
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let urlRequest = try self.request(request, credentials: credentials)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(urlRequest)
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection(cause: error)
        }
        if response.statusCode >= 400 { throw Self.statusError(data, response) }
        let (audio, mimeType) = try Self.read(data, response: response, responseFormat: responseFormat)
        if audio.isEmpty { throw ProviderPort.noAudio(request.text) }
        return ProviderPort.clip(audio: audio, mimeType: mimeType, sampleRate: Self.sampleRate, text: request.text)
    }

    /// The body as upstream reads it: by the declared content type. Returns the audio and the media type the
    /// decoder is given. A failure here is upstream's `APIConnectionError() from e`.
    public static func read(_ data: Data, response: HTTPURLResponse, responseFormat: String) throws -> (Data, String) {
        let mediaType = PyString.strip(String((response.value(forHTTPHeaderField: "Content-Type") ?? "")
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")).lowercased()
        // a server that ignored response_format still declares what it sent
        let mimeType = decodableContentTypes.contains(mediaType) ? mediaType : "audio/\(responseFormat)"
        guard mediaType == sseContentType else {
            // an OpenAI-compatible server that ignored stream_format and returned the audio bytes directly
            return (data, mimeType)
        }
        var audio = Data()
        // httpx decodes the body as UTF-8 with replacement before splitting lines
        for line in ProviderPort.splitlines(String(decoding: data, as: UTF8.self)) {
            guard !line.isEmpty, line.hasPrefix("data: ") else { continue }
            let payload = String(String.UnicodeScalarView(line.unicodeScalars.dropFirst(6)))
            if payload == "[DONE]" { break }
            guard let event = try? ProviderPort.jsonLoads(payload) else { continue }
            let type = event["type"]?.string ?? ""
            if type == "speech.audio.delta" {
                let audioB64 = nonEmpty(event["delta"]) ?? nonEmpty(event["audio"])
                if let audioB64 {
                    do {
                        audio.append(try ProviderPort.b64decode(audioB64))
                    } catch {
                        throw APIError.connection(cause: error)
                    }
                }
            }
            // "speech.audio.done" carries the token usage, which only feeds upstream's metrics
        }
        return (audio, mimeType)
    }

    /// `event.get(key, "") or ...`: a string that is not empty.
    private static func nonEmpty(_ value: PyJSON?) -> String? {
        guard let text = value?.string, !text.isEmpty else { return nil }
        return text
    }

    /// `openai.APIStatusError` as the plugin re-raises it: `APIStatusError(e.message, status_code=,
    /// request_id=, body=e.body)`. The SDK's message is `Error code: <status> - <body>`, the body being the
    /// parsed JSON written as Python writes a dict, and its `body` is the JSON's `error` member when present.
    public static func statusError(_ data: Data, _ response: HTTPURLResponse) -> APIError {
        let status = response.statusCode
        let text = PyString.strip(String(decoding: data, as: UTF8.self))
        var message: String
        var body: String? = text
        if let json = try? PyJSON.parse(Data(text.utf8)) {
            message = "Error code: \(status) - \(ProviderPort.pyRepr(json))"
            if case .object = json, let error = json["error"] {
                body = ProviderPort.pyRepr(error)
            } else {
                body = ProviderPort.pyRepr(json)
            }
        } else {
            message = text.isEmpty ? "Error code: \(status)" : text
        }
        var error = APIError.status(message, statusCode: status, requestID: response.value(forHTTPHeaderField: "x-request-id"),
                                    body: body, cause: ProviderPort.engineError(data, response))
        error.retryAfter = ProviderPort.retryAfter(response)
        return error
    }

    private func url(_ credentials: Credentials, path: String) throws -> URL {
        guard let url = URL(string: ProviderPort.baseURL(credentials, default: Self.defaultBaseURL) + path) else {
            throw EngineError.notConfigured
        }
        return url
    }
}
