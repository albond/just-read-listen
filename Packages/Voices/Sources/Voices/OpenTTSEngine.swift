import Foundation

/// A server of the reader's own that speaks the Open TTS Contract: any engine wrapped in three plain HTTP calls.
/// The address is the server's base URL; the key, when set, is sent as a bearer token.
public struct OpenTTSEngine: CloudEngine {
    /// What the server says about itself at `GET /v1/info`.
    public struct ServerInfo: Sendable, Hashable, Codable {
        public var name: String
        public var version: String
        /// The contract version the server follows, "1" for now.
        public var contract: String
        /// Audio types the server can make, such as "mp3", "wav", "opus".
        public var formats: [String]
        /// The longest text one request may carry; nil when the server does not say.
        public var maxChars: Int?
        /// True when the server tells where each word is said.
        public var timings: Bool

        public init(name: String = "", version: String = "", contract: String = "1", formats: [String] = [],
                    maxChars: Int? = nil, timings: Bool = false) {
            self.name = name
            self.version = version
            self.contract = contract
            self.formats = formats
            self.maxChars = maxChars
            self.timings = timings
        }

        enum CodingKeys: String, CodingKey {
            case name, version, contract, formats, maxChars, features
        }

        enum FeatureKeys: String, CodingKey {
            case timings
        }

        /// Reads the answer loosely: a server that leaves a field out still connects.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
            version = Self.text(container, .version) ?? ""
            contract = Self.text(container, .contract) ?? "1"
            formats = ((try? container.decodeIfPresent([String].self, forKey: .formats)) ?? []).map { $0.lowercased() }
            maxChars = (try? container.decodeIfPresent(Int.self, forKey: .maxChars)) ?? nil
            let features = try? container.nestedContainer(keyedBy: FeatureKeys.self, forKey: .features)
            timings = (try? features?.decodeIfPresent(Bool.self, forKey: .timings)) ?? false
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(version, forKey: .version)
            try container.encode(contract, forKey: .contract)
            try container.encode(formats, forKey: .formats)
            try container.encodeIfPresent(maxChars, forKey: .maxChars)
            var features = container.nestedContainer(keyedBy: FeatureKeys.self, forKey: .features)
            try features.encode(timings, forKey: .timings)
        }

        /// A version may be written as "1" or as 1.
        private static func text(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
            if let value = try? container.decodeIfPresent(String.self, forKey: key) { return value }
            if let value = try? container.decodeIfPresent(Int.self, forKey: key) { return String(value) }
            if let value = try? container.decodeIfPresent(Double.self, forKey: key) { return String(value) }
            return nil
        }
    }

    public static let defaultMaxCharacters = 2000

    public var info: ServerInfo

    public var kind: EngineKind { .server }
    public var maxCharacters: Int {
        guard let limit = info.maxChars, limit > 0 else { return Self.defaultMaxCharacters }
        return limit
    }

    /// The audio type asked for: mp3 when the server makes it, else wav, else what it offers first.
    public var format: String {
        let offered = info.formats
        if offered.isEmpty || offered.contains("mp3") { return "mp3" }
        if offered.contains("wav") { return "wav" }
        return offered.first { ["m4a", "aac"].contains($0) } ?? offered.first ?? "mp3"
    }

    public init(info: ServerInfo = ServerInfo()) {
        self.info = info
    }

    /// Reads the server's info and returns an engine that knows its limits and features.
    public static func connect(_ credentials: Credentials, transport: any HTTPTransport) async throws -> OpenTTSEngine {
        OpenTTSEngine(info: try await fetchInfo(credentials, transport: transport))
    }

    public static func fetchInfo(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServerInfo {
        let request = try makeRequest("v1/info", credentials: credentials)
        let (data, _) = try await transport.checked(request)
        do {
            return try JSONDecoder().decode(ServerInfo.self, from: data)
        } catch {
            throw EngineError.badResponse("The server's info was not understood.")
        }
    }

    // MARK: CloudEngine

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let fresh = try await Self.fetchInfo(credentials, transport: transport)
        // A later contract may change what the fields mean, so the app says so rather than guess.
        guard fresh.contract == "1" else {
            return ServiceStatus(ok: false, message: "The server follows a newer version of the Open TTS Contract. Update the app to use it.")
        }
        let title = [fresh.name.isEmpty ? "Server" : fresh.name, fresh.version].filter { !$0.isEmpty }.joined(separator: " ")
        let words = fresh.timings ? ", follows words" : ""
        return ServiceStatus(ok: true, message: "\(title) works\(words)")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let base = try Self.baseURL(credentials)
        let request = try Self.makeRequest("v1/voices", credentials: credentials)
        let (data, _) = try await transport.checked(request)
        let list: VoiceList
        do {
            list = try JSONDecoder().decode(VoiceList.self, from: data)
        } catch {
            throw EngineError.badResponse("The voice list was not understood.")
        }
        return list.voices.compactMap { voice in
            guard !voice.id.isEmpty else { return nil }
            var languages = voice.languages ?? []
            if let language = voice.language, !language.isEmpty, !languages.contains(language) { languages.insert(language, at: 0) }
            let preview = voice.preview.flatMap { Self.previewURL($0, base: base) }
            let detail = [voice.gender?.capitalized, voice.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            // A voice may say for itself whether it gives word times; otherwise the server's answer applies.
            return VoiceInfo(engine: .server, voiceID: voice.id, name: voice.name ?? voice.id, languages: languages,
                             detail: detail, preview: preview, timings: voice.timings ?? info.timings)
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        var urlRequest = try Self.makeRequest("v1/synthesize", credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if info.timings {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        // The contract's pitch is in semitones, 0 for the voice's own. Each of the app's pitch steps is two
        // semitones, so its -5...5 becomes -10...10.
        let body = SynthesizeBody(text: request.text, voice: request.voice.voiceID, language: request.language,
                                  format: format, speed: 1.0, pitch: Double(request.pitch) * 2, timings: info.timings)
        urlRequest.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await transport.checked(urlRequest)
        let type = (response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("json") {
            return try Self.timedClip(data, text: request.text, format: format)
        }
        guard !data.isEmpty else { throw EngineError.badResponse("No audio in the answer.") }
        return SpeechClip(audio: data, format: Self.format(ofContentType: type) ?? format)
    }

    // MARK: Reading answers

    /// The JSON answer with the audio in base64 and the words' times. Places given by the server are kept
    /// when they all fit the text; otherwise each word is looked for in the text.
    static func timedClip(_ data: Data, text: String, format: String) throws -> SpeechClip {
        let answer: TimedAnswer
        do {
            answer = try JSONDecoder().decode(TimedAnswer.self, from: data)
        } catch {
            throw EngineError.badResponse("The speech answer was not understood.")
        }
        guard let audio = Data(base64Encoded: answer.audio, options: .ignoreUnknownCharacters), !audio.isEmpty else {
            throw EngineError.badResponse("No audio in the answer.")
        }
        let entries = answer.timings ?? []
        let length = (text as NSString).length
        let placed: [WordTiming]? = entries.isEmpty ? [] : {
            var result: [WordTiming] = []
            for entry in entries {
                guard let offset = entry.offset, let size = entry.length, offset >= 0, size > 0, offset + size <= length else { return nil }
                result.append(WordTiming(offset: offset, length: size, start: entry.start, end: entry.end))
            }
            return result
        }()
        let timings = placed ?? Timings.place(words: entries.map { ($0.word ?? "", $0.start, $0.end) }, in: text)
        let kind = answer.format.map { $0.lowercased() }.flatMap { $0.isEmpty ? nil : $0 } ?? format
        return SpeechClip(audio: audio, format: kind, timings: timings)
    }

    /// "audio/mpeg" → "mp3", and the other types a player opens.
    static func format(ofContentType type: String) -> String? {
        let main = type.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        switch main {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave": return "wav"
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": return "m4a"
        case "audio/ogg", "audio/opus": return "opus"
        case "audio/flac": return "flac"
        default: return nil
        }
    }

    // MARK: Requests

    /// The server's address. One typed without a scheme, like "192.168.1.10:8080", is taken as plain http,
    /// which is how such servers on a home network usually run.
    static func baseURL(_ credentials: Credentials) throws -> URL {
        var address = credentials.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { throw EngineError.notConfigured }
        let lower = address.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { address = "http://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        guard let url = URL(string: address + "/"), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host() != nil else {
            throw EngineError.notConfigured
        }
        return url
    }

    /// Where a voice's sample is: a full address as it is, or a path under the base address, kept under the
    /// base's own path, so "/v1/preview/oksana" on "https://tts.example.com/speech" is under "/speech".
    static func previewURL(_ value: String, base: URL) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let full = URL(string: trimmed), let scheme = full.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            return full
        }
        let path = String(trimmed.drop { $0 == "/" })
        return URL(string: path, relativeTo: base)?.absoluteURL
    }

    static func makeRequest(_ path: String, credentials: Credentials) throws -> URLRequest {
        let base = try baseURL(credentials)
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        let token = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private struct SynthesizeBody: Encodable {
        var text: String
        var voice: String
        var language: String
        var format: String
        var speed: Double
        var pitch: Double
        var timings: Bool
    }

    private struct VoiceList: Decodable {
        var voices: [Voice]
    }

    private struct Voice: Decodable {
        var id: String
        var name: String?
        var language: String?
        var languages: [String]?
        var gender: String?
        var description: String?
        var preview: String?
        var timings: Bool?
    }

    private struct TimedAnswer: Decodable {
        struct Entry: Decodable {
            var word: String?
            var start: Double
            var end: Double
            var offset: Int?
            var length: Int?
        }
        var audio: String
        var format: String?
        var timings: [Entry]?
    }
}
