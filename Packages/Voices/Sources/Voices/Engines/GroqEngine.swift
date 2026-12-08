// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-groq/livekit/plugins/groq/tts.py (TTS, ChunkedStream._run) and
// models.py (TTSModels, TTSVoices). The key check and the voice list are ours.

import Foundation

/// Groq's Orpheus voices through its OpenAI-style `audio/speech` endpoint; the answer is a 48 kHz WAV.
public struct GroqEngine: CloudEngine {
    public static let defaultBaseURL = "https://api.groq.com/openai/v1"
    public static let sampleRate = 48000
    public static let defaultModel = "canopylabs/orpheus-v1-english"
    public static let defaultVoice = "autumn"
    public static let arabicModel = "canopylabs/orpheus-arabic-saudi"
    /// `TTSVoices`, by the model that speaks them.
    public static let englishVoices = ["autumn", "diana", "hannah", "austin", "daniel", "troy"]
    public static let arabicVoices = ["fahad", "sultan", "lulwa", "noura"]

    public var kind: EngineKind { .groq }
    /// Groq's limit for Orpheus input (not from LiveKit).
    public var maxCharacters: Int { 200 }

    public init() {}

    /// Ours: lists the models, which needs a working key and costs nothing.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        var request = URLRequest(url: try url(credentials, path: "/models"))
        request.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// Ours: the plugin's voices with the model and language each belongs to.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        // a voice list only for a set-up service, as every engine
        _ = try ProviderPort.key(credentials)
        return Self.englishVoices.map {
            VoiceInfo(engine: .groq, voiceID: $0, name: $0.capitalized, languages: ["en"], detail: "Orpheus", model: Self.defaultModel)
        } + Self.arabicVoices.map {
            VoiceInfo(engine: .groq, voiceID: $0, name: $0.capitalized, languages: ["ar-SA"], detail: "Orpheus Arabic", model: Self.arabicModel)
        }
    }

    public func request(_ request: SynthesisRequest, credentials: Credentials) throws -> URLRequest {
        var urlRequest = URLRequest(url: try url(credentials, path: "/audio/speech"))
        urlRequest.httpMethod = "POST"
        // aiohttp.ClientTimeout(total=30, sock_connect=conn_options.timeout)
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("Bearer \(try ProviderPort.key(credentials))", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = Self.body(model: request.voice.model.isEmpty ? Self.defaultModel : request.voice.model,
                                        voice: request.voice.voiceID.isEmpty ? Self.defaultVoice : request.voice.voiceID,
                                        input: request.text).data(.python)
        return urlRequest
    }

    /// aiohttp's `json=`: `json.dumps` with its defaults.
    public static func body(model: String, voice: String, input: String) -> PyJSON {
        .object([("model", .string(model)), ("voice", .string(voice)), ("input", .string(input)), ("response_format", "wav")])
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let urlRequest = try self.request(request, credentials: credentials)
        do {
            let (data, response) = try await transport.send(urlRequest)
            try ProviderPort.raiseForStatus(data, response)
            if !ProviderPort.contentType(response).hasPrefix("audio") {
                // raised inside the `try`, so the last `except Exception` turns it into a connection error
                throw APIError.connection(cause: APIError("Groq returned non-audio data", body: String(decoding: data, as: UTF8.self)))
            }
            if data.isEmpty { throw ProviderPort.noAudio(request.text) }
            return ProviderPort.clip(audio: data, mimeType: "audio/wav", sampleRate: Self.sampleRate, text: request.text)
        } catch let failure as ProviderPort.ResponseError {
            throw ProviderPort.statusError(failure.message, failure)
        } catch let error as APIError {
            throw error
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection(cause: error)
        }
    }

    private func url(_ credentials: Credentials, path: String) throws -> URL {
        guard let url = URL(string: ProviderPort.baseURL(credentials, default: Self.defaultBaseURL) + path) else {
            throw EngineError.notConfigured
        }
        return url
    }
}
