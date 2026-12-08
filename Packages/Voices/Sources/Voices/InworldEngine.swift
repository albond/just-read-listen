import Foundation

/// Inworld TTS: one plain request gives mp3 and the time of each word, so the text follows the voice word by word.
public struct InworldEngine: CloudEngine {
    public static let host = URL(string: "https://api.inworld.ai")!
    public static let defaultModel = "inworld-tts-2"

    public var kind: EngineKind { .inworld }
    /// Inworld counts the limit in UTF-16 units, which is how the app's text is measured too.
    public var maxCharacters: Int { 2000 }

    /// The model given to every voice the engine lists.
    public var model: String

    public init(model: String = InworldEngine.defaultModel) {
        self.model = model
    }

    /// Asks for one voice: cheap, and refused when the key is wrong.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let request = try Self.request(path: "/voices/v1/voices", query: [URLQueryItem(name: "pageSize", value: "1")],
                                       credentials: credentials)
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// The built-in voices and the workspace's own, page by page.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        var result: [VoiceInfo] = []
        var token: String?
        for _ in 0..<20 {
            var query = [URLQueryItem(name: "pageSize", value: "500")]
            if let token { query.append(URLQueryItem(name: "pageToken", value: token)) }
            let request = try Self.request(path: "/voices/v1/voices", query: query, credentials: credentials)
            let (data, _) = try await transport.checked(request)
            let page: VoicePage
            do {
                page = try JSONDecoder().decode(VoicePage.self, from: data)
            } catch {
                throw EngineError.badResponse("The voice list was not understood.")
            }
            result += page.voices.compactMap { $0.info(model: model) }
            guard let next = page.nextPageToken, !next.isEmpty, next != token else { break }
            token = next
        }
        return result
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        var urlRequest = try Self.request(path: "/tts/v1/voice", credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = SpeakBody(text: request.text, voiceId: request.voice.voiceID,
                             modelId: request.voice.model.isEmpty ? model : request.voice.model,
                             audioConfig: .init(audioEncoding: "MP3", sampleRateHertz: 24000, bitRate: 128_000, speakingRate: 1.0),
                             timestampType: "WORD")
        urlRequest.httpBody = try JSONEncoder().encode(body)
        let (data, _) = try await transport.checked(urlRequest)
        let answer: SpeakAnswer
        do {
            answer = try JSONDecoder().decode(SpeakAnswer.self, from: data)
        } catch {
            throw EngineError.badResponse("The speech answer was not understood.")
        }
        guard let audio = Data(base64Encoded: answer.audioContent), !audio.isEmpty else {
            throw EngineError.badResponse("No audio in the answer.")
        }
        var words: [(text: String, start: Double, end: Double)] = []
        if let alignment = answer.timestampInfo?.wordAlignment {
            let list = alignment.words ?? []
            let starts = alignment.wordStartTimeSeconds ?? []
            let ends = alignment.wordEndTimeSeconds ?? []
            for index in 0..<min(list.count, starts.count, ends.count) {
                words.append((list[index], starts[index], ends[index]))
            }
        }
        return SpeechClip(audio: audio, format: "mp3", timings: Timings.place(words: words, in: request.text))
    }

    /// The key from the Inworld portal is already the Base64 credential and is sent as it is.
    static func request(path: String, query: [URLQueryItem] = [], credentials: Credentials) throws -> URLRequest {
        var key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased().hasPrefix("basic ") { key = String(key.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents(url: host.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Basic \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    private struct SpeakBody: Encodable {
        struct AudioConfig: Encodable {
            var audioEncoding: String
            var sampleRateHertz: Int
            var bitRate: Int
            var speakingRate: Double
        }
        var text: String
        var voiceId: String
        var modelId: String
        var audioConfig: AudioConfig
        var timestampType: String
    }

    private struct SpeakAnswer: Decodable {
        struct TimestampInfo: Decodable { var wordAlignment: WordAlignment? }
        struct WordAlignment: Decodable {
            var words: [String]?
            var wordStartTimeSeconds: [Double]?
            var wordEndTimeSeconds: [Double]?
        }
        var audioContent: String
        var timestampInfo: TimestampInfo?
    }

    private struct VoicePage: Decodable {
        var voices: [Voice]
        var nextPageToken: String?
    }

    private struct Voice: Decodable {
        var voiceId: String?
        var displayName: String?
        var description: String?
        var languageCode: String?
        var promptLanguages: [String]?
        var languages: [String]?
        var gender: String?
        var source: String?

        func info(model: String) -> VoiceInfo? {
            guard let voiceId, !voiceId.isEmpty else { return nil }
            var tags = (promptLanguages ?? []).filter { !$0.isEmpty }
            if tags.isEmpty, let languageCode, !languageCode.isEmpty { tags = [languageCode] }
            if tags.isEmpty { tags = (languages ?? []).filter { !$0.isEmpty } }
            let detail = [gender?.capitalized, source == "SYSTEM" || source == nil ? nil : "Your voice", description]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            let name = displayName.flatMap { $0.isEmpty ? nil : $0 } ?? voiceId
            return VoiceInfo(engine: .inworld, voiceID: voiceId, name: name, languages: tags, detail: detail,
                             model: model, timings: true)
        }
    }
}
