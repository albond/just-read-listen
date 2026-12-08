// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-lmnt/livekit/plugins/lmnt/tts.py (TTS, ChunkedStream._run) and
// models.py. The key check, the voice list and the choice of language from the book are ours.

import Foundation

/// LMNT: `POST /v1/ai/speech/bytes`, one request per clip.
public struct LMNTEngine: CloudEngine {
    public static let speechURL = URL(string: "https://api.lmnt.com/v1/ai/speech/bytes")!
    /// Ours: the voice list.
    public static let voicesURL = URL(string: "https://api.lmnt.com/v1/ai/voice/list")!
    public static let defaultModel = "blizzard"
    public static let defaultVoice = "leah"
    /// `MIME_TYPE`.
    public static let mimeTypes: [String: String] = [
        "aac": "audio/aac",
        "mp3": "audio/mpeg",
        "mulaw": "audio/basic",
        "raw": "application/octet-stream",
        "wav": "audio/wav",
    ]
    /// `LMNTLanguages`.
    public static let languages = ["auto", "de", "en", "es", "fr", "hi", "id", "it", "ja", "ko", "nl", "pl", "pt", "ru",
                                   "sv", "th", "tr", "uk", "vi", "zh"]
    /// `LMNTModels`.
    public static let models = ["blizzard", "aurora"]

    public var kind: EngineKind { .lmnt }
    /// LMNT's limit for one request (not from LiveKit).
    public var maxCharacters: Int { 5000 }

    /// `aac`, `mp3`, `mulaw`, `raw` or `wav`; upstream's default is mp3.
    public var format: String
    /// 8000, 16000 or 24000.
    public var sampleRate: Int
    public var temperature: Double
    public var topP: Double

    public init(format: String = "mp3", sampleRate: Int = 24000, temperature: Double = 1.0, topP: Double = 0.8) {
        self.format = format
        self.sampleRate = sampleRate
        self.temperature = temperature
        self.topP = topP
    }

    /// Ours: asks for the voice list.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        _ = try await transport.checked(try listRequest(credentials))
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// Ours: every voice the account can use, each with both models. The voices speak every language the
    /// model knows, so no languages are given.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let (data, _) = try await transport.checked(try listRequest(credentials))
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw EngineError.badResponse("The voice list was not understood.")
        }
        var result: [VoiceInfo] = []
        for item in list {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let name = item["name"] as? String ?? id
            let gender = (item["gender"] as? String).map { $0 == "F" ? "Feminine" : $0 == "M" ? "Masculine" : $0 } ?? ""
            let description = item["description"] as? String ?? ""
            let preview = (item["preview_url"] as? String).flatMap(URL.init(string:))
            for model in Self.models {
                let detail = [gender, model.capitalized, description].filter { !$0.isEmpty }.joined(separator: " · ")
                result.append(VoiceInfo(engine: .lmnt, voiceID: id, name: name, languages: [], detail: detail,
                                        preview: preview, model: model))
            }
        }
        return result
    }

    private func listRequest(_ credentials: Credentials) throws -> URLRequest {
        var request = URLRequest(url: Self.voicesURL)
        request.setValue(try ProviderPort.key(credentials), forHTTPHeaderField: "X-API-Key")
        return request
    }

    /// The language sent: upstream's default is "auto" for blizzard and "en" otherwise. Ours: the book's
    /// language when LMNT lists it.
    public static func language(for tag: String, model: String) -> String {
        let base = LanguageTag.base(tag)
        if !base.isEmpty, base != "auto", languages.contains(base) { return base }
        return model == "blizzard" ? "auto" : "en"
    }

    public func request(_ request: SynthesisRequest, credentials: Credentials) throws -> URLRequest {
        let model = request.voice.model.isEmpty ? Self.defaultModel : request.voice.model
        var urlRequest = URLRequest(url: Self.speechURL)
        urlRequest.httpMethod = "POST"
        // aiohttp.ClientTimeout(total=30, sock_connect=conn_options.timeout)
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(try ProviderPort.key(credentials), forHTTPHeaderField: "X-API-Key")
        urlRequest.httpBody = Self.body(text: request.text, voice: request.voice.voiceID.isEmpty ? Self.defaultVoice : request.voice.voiceID,
                                        language: Self.language(for: request.language, model: model), sampleRate: sampleRate,
                                        model: model, format: format, temperature: temperature, topP: topP).data(.python)
        return urlRequest
    }

    /// aiohttp's `json=`: `json.dumps` with its defaults, in the plugin's order.
    public static func body(text: String, voice: String, language: String, sampleRate: Int, model: String, format: String,
                            temperature: Double, topP: Double) -> PyJSON {
        .object([
            ("text", .string(text)),
            ("voice", .string(voice)),
            ("language", .string(language)),
            ("sample_rate", .int(sampleRate)),
            ("model", .string(model)),
            ("format", .string(format)),
            ("temperature", .float(temperature)),
            ("top_p", .float(topP)),
        ])
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let urlRequest = try self.request(request, credentials: credentials)
        do {
            let (data, response) = try await transport.send(urlRequest)
            try ProviderPort.raiseForStatus(data, response)
            // MIME_TYPE[format]: an unknown format is a KeyError, caught as a connection error
            guard let mimeType = Self.mimeTypes[format] else {
                throw APIError.connection(cause: EngineError.unsupported("Unknown LMNT format \(format)."))
            }
            if data.isEmpty { throw ProviderPort.noAudio(request.text) }
            if mimeType == "audio/basic" {
                throw EngineError.unsupported("Mu-law audio cannot be played.")
            }
            return ProviderPort.clip(audio: data, mimeType: mimeType, sampleRate: sampleRate, text: request.text)
        } catch let failure as ProviderPort.ResponseError {
            throw ProviderPort.httpError(failure)
        } catch let error as APIError {
            throw error
        } catch let error as EngineError {
            throw error
        } catch {
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection(cause: error)
        }
    }
}
