import Foundation

/// ElevenLabs: natural voices that report the time of every character, so the text follows the voice word by word.
public struct ElevenLabsEngine: CloudEngine {
    /// A speech model the account can use with any of its voices.
    public struct Model: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        public var detail: String
        /// True when the model takes the language of the text as a hint.
        public var takesLanguage: Bool
        /// True when numbers and dates are spelled out only if asked, so the engine asks.
        public var needsNormalization: Bool

        public init(id: String, name: String, detail: String, takesLanguage: Bool, needsNormalization: Bool) {
            self.id = id
            self.name = name
            self.detail = detail
            self.takesLanguage = takesLanguage
            self.needsNormalization = needsNormalization
        }
    }

    /// The models offered for reading books, the steadiest first.
    public static let models: [Model] = [
        Model(id: "eleven_multilingual_v2", name: "Multilingual v2", detail: "Steadiest on long text, 29 languages",
              takesLanguage: false, needsNormalization: false),
        Model(id: "eleven_flash_v2_5", name: "Flash v2.5", detail: "About half the price, 32 languages",
              takesLanguage: true, needsNormalization: true),
        Model(id: "eleven_v3", name: "v3", detail: "Most expressive, 70+ languages",
              takesLanguage: true, needsNormalization: false),
    ]

    public static let defaultModel = "eleven_multilingual_v2"
    public static let defaultHost = "api.elevenlabs.io"

    public var kind: EngineKind { .elevenLabs }
    public var maxCharacters: Int { 5000 }

    /// The model given to every voice the engine lists.
    public var model: String

    public init(model: String = ElevenLabsEngine.defaultModel) {
        self.model = model
    }

    // MARK: Account

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let request = try makeRequest("/v1/user/subscription", credentials: credentials)
        let (data, response) = try await transport.send(request)
        if response.statusCode == 403 {
            // A key limited to some endpoints may not read the plan; it still works if it can list voices.
            let probe = try makeRequest("/v2/voices", query: [URLQueryItem(name: "page_size", value: "1")], credentials: credentials)
            _ = try await transport.checked(probe)
            return ServiceStatus(ok: true, message: "Key works")
        }
        let (checkedData, _) = try URLSessionTransport.checkStatus(data: data, response: response)
        guard let plan = try? JSONDecoder().decode(Subscription.self, from: checkedData) else {
            return ServiceStatus(ok: true, message: "Key works")
        }
        guard let used = plan.character_count, let limit = plan.character_limit else {
            return ServiceStatus(ok: true, message: "Key works")
        }
        let left = max(0, limit - used)
        return ServiceStatus(ok: true, message: "\(Self.grouped(left)) of \(Self.grouped(limit)) characters left")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        var result: [VoiceInfo] = []
        var token: String?
        var seen: Set<String> = []
        repeat {
            var query = [URLQueryItem(name: "page_size", value: "100")]
            if let token { query.append(URLQueryItem(name: "next_page_token", value: token)) }
            let request = try makeRequest("/v2/voices", query: query, credentials: credentials)
            let (data, _) = try await transport.checked(request)
            let page: VoicePage
            do {
                page = try JSONDecoder().decode(VoicePage.self, from: data)
            } catch {
                throw EngineError.badResponse("The voice list could not be read.")
            }
            result += page.voices.map(voiceInfo)
            // Stop when the service says there is no more, or gives no way to the next page.
            let next = page.next_page_token.flatMap { $0.isEmpty ? nil : $0 }
            token = (page.has_more ?? (next != nil)) ? next : nil
            // A page that points back to one already read would go round for ever.
            if let next = token, !seen.insert(next).inserted { token = nil }
        } while token != nil
        return result
    }

    // MARK: Speech

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let modelID = request.voice.model.isEmpty ? model : request.voice.model
        let known = Self.models.first { $0.id == modelID }
        var body = SpeechBody(text: request.text, model_id: modelID)
        if !request.previousText.isEmpty { body.previous_text = request.previousText }
        if !request.nextText.isEmpty { body.next_text = request.nextText }
        // Flash leaves numbers and dates as written unless asked; a book needs them read as words.
        if known?.needsNormalization ?? modelID.contains("flash") { body.apply_text_normalization = "on" }
        // Multilingual v2 refuses a language hint; the newer models take it.
        let takesLanguage = known?.takesLanguage ?? (modelID != Self.defaultModel)
        let language = LanguageTag.base(request.language)
        if takesLanguage, language.count == 2 { body.language_code = language }

        var urlRequest = try makeRequest("/v1/text-to-speech/\(Self.pathSegment(request.voice.voiceID))/with-timestamps",
                                         query: [URLQueryItem(name: "output_format", value: "mp3_44100_128")], credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, _) = try await transport.checked(urlRequest)
        let answer: SpeechAnswer
        do {
            answer = try JSONDecoder().decode(SpeechAnswer.self, from: data)
        } catch {
            throw EngineError.badResponse("The speech could not be read.")
        }
        guard let audio = Data(base64Encoded: answer.audio_base64), !audio.isEmpty else {
            throw EngineError.badResponse("The speech came without audio.")
        }
        // The times follow the text as sent; without them the clip still plays, only without word marks.
        var timings: [WordTiming] = []
        if let alignment = answer.alignment {
            timings = Timings.words(text: request.text, characters: alignment.characters,
                                    starts: alignment.character_start_times_seconds, ends: alignment.character_end_times_seconds)
        }
        return SpeechClip(audio: audio, format: "mp3", timings: timings)
    }

    // MARK: Requests

    /// The host the account lives on: the user's residency host, or the main one.
    static func host(_ credentials: Credentials) -> String {
        var host = credentials.region.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where host.lowercased().hasPrefix(prefix) {
            host.removeFirst(prefix.count)
        }
        // Only the host is kept: a pasted address may carry a path such as "/v1/".
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        return host.isEmpty ? defaultHost : host
    }

    private func makeRequest(_ path: String, query: [URLQueryItem] = [], credentials: Credentials) throws -> URLRequest {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.host(credentials)
        components.percentEncodedPath = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func pathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? value
    }

    private static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    private func voiceInfo(_ voice: Voice) -> VoiceInfo {
        var languages: [String] = []
        for verified in voice.verified_languages ?? [] {
            if let tag = (verified.locale?.isEmpty == false ? verified.locale : verified.language), !tag.isEmpty,
               !languages.contains(tag) {
                languages.append(tag)
            }
        }
        if languages.isEmpty, let language = voice.labels?["language"], !language.isEmpty {
            languages = [language]
        }
        let labels = voice.labels ?? [:]
        let detail = [labels["gender"], labels["accent"], labels["age"], voice.category]
            .compactMap { $0 }.filter { !$0.isEmpty }.map { $0.replacingOccurrences(of: "_", with: " ") }
            .joined(separator: " · ")
        let preview = voice.preview_url.flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return VoiceInfo(engine: .elevenLabs, voiceID: voice.voice_id, name: voice.name ?? voice.voice_id, languages: languages,
                         detail: detail, preview: preview, model: model, timings: true)
    }

    // MARK: Wire types

    private struct Subscription: Decodable {
        var character_count: Int?
        var character_limit: Int?
    }

    private struct VoicePage: Decodable {
        var voices: [Voice]
        var has_more: Bool?
        var next_page_token: String?
    }

    private struct Voice: Decodable {
        var voice_id: String
        var name: String?
        var category: String?
        var labels: [String: String]?
        var preview_url: String?
        var verified_languages: [VerifiedLanguage]?

        enum CodingKeys: String, CodingKey { case voice_id, name, category, labels, preview_url, verified_languages }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            voice_id = try container.decode(String.self, forKey: .voice_id)
            name = try? container.decodeIfPresent(String.self, forKey: .name)
            category = try? container.decodeIfPresent(String.self, forKey: .category)
            // Labels are text, but a stray value of another kind must not lose the voice.
            labels = try? container.decodeIfPresent([String: String].self, forKey: .labels)
            preview_url = try? container.decodeIfPresent(String.self, forKey: .preview_url)
            verified_languages = try? container.decodeIfPresent([VerifiedLanguage].self, forKey: .verified_languages)
        }
    }

    private struct VerifiedLanguage: Decodable {
        var language: String?
        var locale: String?
    }

    private struct SpeechBody: Encodable {
        var text: String
        var model_id: String
        var previous_text: String?
        var next_text: String?
        var language_code: String?
        var apply_text_normalization: String?
    }

    private struct SpeechAnswer: Decodable {
        var audio_base64: String
        var alignment: Alignment?
    }

    private struct Alignment: Decodable {
        var characters: [String]
        var character_start_times_seconds: [Double]
        var character_end_times_seconds: [Double]
    }
}
