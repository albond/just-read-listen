import Foundation

/// Cartesia Sonic: quick voices that report where each word is said. The timed answer comes as a stream of raw
/// samples, which the engine gathers and wraps in a WAV so a player can open it.
public struct CartesiaEngine: CloudEngine {
    public static let host = URL(string: "https://api.cartesia.ai")!
    /// The API version every request names; Cartesia accepts only this one at the moment.
    public static let apiVersion = "2026-08-14"
    public static let defaultModel = "sonic-3.6"
    public static let sampleRate = 24000

    public var kind: EngineKind { .cartesia }
    public var maxCharacters: Int { 2000 }

    /// The model given to every voice the engine lists.
    public var model: String

    public init(model: String = CartesiaEngine.defaultModel) {
        self.model = model
    }

    /// Asks for one voice: cheap, and refused when the key is wrong.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let request = try Self.request(path: "/voices", query: [URLQueryItem(name: "limit", value: "1")], credentials: credentials)
        _ = try await transport.checked(request)
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// Every voice, page by page.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        var result: [VoiceInfo] = []
        var cursor: String?
        // A guard against a service that keeps saying there is more.
        for _ in 0..<50 {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "starting_after", value: cursor)) }
            let request = try Self.request(path: "/voices", query: query, credentials: credentials)
            let (data, _) = try await transport.checked(request)
            let page: VoicePage
            do {
                page = try JSONDecoder().decode(VoicePage.self, from: data)
            } catch {
                throw EngineError.badResponse("The voice list was not understood.")
            }
            result += page.data.filter { $0.status != "archived" }.map { $0.info(model: model) }
            // The cursor is the last voice's id; it is taken from the page when the service leaves it out.
            guard page.hasMore == true, let next = page.nextPage ?? page.data.last?.id, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return result
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        var urlRequest = try Self.request(path: "/tts/sse", credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let language = LanguageTag.base(request.language)
        let body = SpeakBody(model_id: request.voice.model.isEmpty ? model : request.voice.model,
                             transcript: request.text,
                             voice: .init(id: request.voice.voiceID),
                             output_format: .init(container: "raw", encoding: "pcm_s16le", sample_rate: Self.sampleRate),
                             language: language.isEmpty ? nil : language,
                             add_timestamps: true)
        urlRequest.httpBody = try JSONEncoder().encode(body)
        let (data, _) = try await transport.checked(urlRequest)
        return try Self.clip(fromEvents: data, text: request.text)
    }

    /// Reads the stream of events: audio pieces in base64, word times, and the end or an error.
    static func clip(fromEvents data: Data, text: String) throws -> SpeechClip {
        guard let stream = String(data: data, encoding: .utf8) else { throw EngineError.badResponse("The answer is not text.") }
        var pcm = Data()
        var words: [(text: String, start: Double, end: Double)] = []
        for payload in events(in: stream) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            switch object["type"] as? String {
            case "chunk":
                if let base64 = object["data"] as? String, let bytes = Data(base64Encoded: base64) { pcm.append(bytes) }
            case "timestamps":
                guard let stamps = object["word_timestamps"] as? [String: Any],
                      let list = stamps["words"] as? [String],
                      let starts = stamps["start"] as? [NSNumber],
                      let ends = stamps["end"] as? [NSNumber] else { continue }
                for index in 0..<min(list.count, starts.count, ends.count) {
                    words.append((list[index], starts[index].doubleValue, ends[index].doubleValue))
                }
            case "error":
                let code = (object["status_code"] as? NSNumber)?.intValue ?? 500
                let message = object["message"] as? String ?? object["error"] as? String ?? object["title"] as? String ?? ""
                throw EngineError.service(code, message)
            default:
                continue
            }
        }
        guard !pcm.isEmpty else { throw EngineError.badResponse("No audio in the answer.") }
        return SpeechClip(audio: Audio.wav(pcm16: pcm, sampleRate: sampleRate), format: "wav",
                          timings: Timings.place(words: words, in: text))
    }

    /// The data of each event: the `data:` lines of a block, joined, blocks parted by an empty line.
    static func events(in stream: String) -> [String] {
        var result: [String] = []
        var current: [String] = []
        let lines = stream.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for line in lines {
            if line.isEmpty {
                if !current.isEmpty { result.append(current.joined(separator: "\n")) }
                current = []
            } else if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                current.append(String(value))
            }
        }
        if !current.isEmpty { result.append(current.joined(separator: "\n")) }
        return result
    }

    static func request(path: String, query: [URLQueryItem] = [], credentials: Credentials) throws -> URLRequest {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents(url: host.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(apiVersion, forHTTPHeaderField: "Cartesia-Version")
        return request
    }

    private struct SpeakBody: Encodable {
        struct Voice: Encodable { var id: String }
        struct Format: Encodable {
            var container: String
            var encoding: String
            var sample_rate: Int
        }
        var model_id: String
        var transcript: String
        var voice: Voice
        var output_format: Format
        var language: String?
        var add_timestamps: Bool
    }

    private struct VoicePage: Decodable {
        var data: [Voice]
        var hasMore: Bool?
        var nextPage: String?

        enum CodingKeys: String, CodingKey {
            case data
            case hasMore = "has_more"
            case nextPage = "next_page"
        }
    }

    private struct Voice: Decodable {
        struct Accent: Decodable { var locale: String? }
        var id: String
        var name: String
        var tagline: String?
        var description: String?
        var language: String?
        var accents: [Accent]?
        var gender: String?
        var status: String?

        func info(model: String) -> VoiceInfo {
            var languages = (accents ?? []).compactMap(\.locale).filter { !$0.isEmpty }
            if languages.isEmpty, let language, !language.isEmpty { languages = [language] }
            let gender: String = switch self.gender {
            case "feminine": "Feminine"
            case "masculine": "Masculine"
            case "gender_neutral": "Neutral"
            default: ""
            }
            let lead = [tagline, description].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            let detail = [gender, lead].filter { !$0.isEmpty }.joined(separator: " · ")
            // Cartesia's samples need the key to be heard, so no preview address is given.
            return VoiceInfo(engine: .cartesia, voiceID: id, name: name, languages: languages, detail: detail,
                             model: model, timings: true)
        }
    }
}
