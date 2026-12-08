import Foundation

/// Gemini speech through the Gemini API with a Google AI Studio key. The voices speak many languages and find the
/// language on their own; they give no word times, so the text follows sentence by sentence.
public struct GeminiEngine: CloudEngine {
    /// A speech model the key can use with any of the voices.
    public struct Model: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        public var detail: String

        public init(id: String, name: String, detail: String) {
            self.id = id
            self.name = name
            self.detail = detail
        }
    }

    public static let models: [Model] = [
        Model(id: "gemini-3.8-flash-tts", name: "3.8 Flash TTS", detail: "Best quality, 130+ languages"),
        Model(id: "gemini-3.8-flash-lite-tts", name: "3.8 Flash-Lite TTS", detail: "Cheaper, 100+ languages"),
    ]

    public static let defaultModel = "gemini-3.8-flash-tts"
    public static let host = "generativelanguage.googleapis.com"
    /// The sound comes as 16-bit mono at this rate.
    public static let sampleRate = 24000

    /// The prebuilt voices, each with the word the service uses to describe it.
    public static let prebuiltVoices: [(name: String, style: String)] = [
        ("Zephyr", "Bright"), ("Puck", "Upbeat"), ("Charon", "Informative"), ("Kore", "Firm"), ("Fenrir", "Excitable"),
        ("Leda", "Youthful"), ("Orus", "Firm"), ("Aoede", "Breezy"), ("Callirrhoe", "Easy-going"), ("Autonoe", "Bright"),
        ("Enceladus", "Breathy"), ("Iapetus", "Clear"), ("Umbriel", "Easy-going"), ("Algieba", "Smooth"), ("Despina", "Smooth"),
        ("Erinome", "Clear"), ("Algenib", "Gravelly"), ("Rasalgethi", "Informative"), ("Laomedeia", "Upbeat"), ("Achernar", "Soft"),
        ("Alnilam", "Firm"), ("Schedar", "Even"), ("Gacrux", "Mature"), ("Pulcherrima", "Forward"), ("Achird", "Friendly"),
        ("Zubenelgenubi", "Casual"), ("Vindemiatrix", "Gentle"), ("Sadachbia", "Lively"), ("Sadaltager", "Knowledgeable"),
        ("Sulafat", "Warm"),
    ]

    public var kind: EngineKind { .gemini }
    public var maxCharacters: Int { 3000 }

    /// The model given to every voice the engine lists.
    public var model: String

    public init(model: String = GeminiEngine.defaultModel) {
        self.model = model
    }

    // MARK: Account

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let request = try makeRequest("/v1beta/voices", query: [URLQueryItem(name: "type", value: "prebuilt"),
                                                                URLQueryItem(name: "page_size", value: "1")], credentials: credentials)
        _ = try await GoogleEngine.send(request, transport: transport)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let modelName = Self.models.first { $0.id == model }?.name ?? model
        return Self.prebuiltVoices.map { voice in
            VoiceInfo(engine: .gemini, voiceID: voice.name, name: voice.name, languages: [], detail: "\(voice.style) · \(modelName)",
                      model: model, timings: false)
        }
    }

    // MARK: Speech

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let body = SpeechBody(model: request.voice.model.isEmpty ? model : request.voice.model,
                              input: [.init(type: "user_input", content: [.init(type: "text", text: request.text)])],
                              response_format: .init(type: "audio"),
                              generation_config: .init(speech_config: [.init(voice: request.voice.voiceID)]))
        var urlRequest = try makeRequest("/v1beta/interactions", credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, _) = try await GoogleEngine.send(urlRequest, transport: transport)
        let answer: Interaction
        do {
            answer = try JSONDecoder().decode(Interaction.self, from: data)
        } catch {
            throw EngineError.badResponse("The speech could not be read.")
        }
        // The sound is the last audio part of what the model gave back.
        let encoded = (answer.steps ?? [])
            .filter { $0.type == "model_output" }
            .flatMap { $0.content ?? [] }
            .last { $0.type == "audio" && $0.data != nil }?.data
        guard let encoded, let audio = Data(base64Encoded: encoded), !audio.isEmpty else {
            throw EngineError.badResponse("The speech came without audio.")
        }
        // A WAV file plays as it is; bare samples get a WAV header.
        let wav = audio.prefix(4) == Data("RIFF".utf8) ? audio : Audio.wav(pcm16: audio, sampleRate: Self.sampleRate)
        return SpeechClip(audio: wav, format: "wav")
    }

    // MARK: Requests

    private func makeRequest(_ path: String, query: [URLQueryItem] = [], credentials: Credentials) throws -> URLRequest {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.host
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // MARK: Wire types

    private struct SpeechBody: Encodable {
        struct Part: Encodable {
            var type: String
            var text: String
        }
        struct Turn: Encodable {
            var type: String
            var content: [Part]
        }
        struct ResponseFormat: Encodable {
            var type: String
        }
        struct Speaker: Encodable {
            var voice: String
        }
        struct GenerationConfig: Encodable {
            var speech_config: [Speaker]
        }
        var model: String
        var input: [Turn]
        var response_format: ResponseFormat
        var generation_config: GenerationConfig
    }

    private struct Interaction: Decodable {
        var steps: [Step]?
    }

    private struct Step: Decodable {
        var type: String?
        var content: [Content]?
    }

    private struct Content: Decodable {
        var type: String?
        var data: String?
    }
}
