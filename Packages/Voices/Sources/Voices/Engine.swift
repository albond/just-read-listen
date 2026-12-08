import Foundation

/// A service or program that turns text into speech, other than the system's own voices.
public enum EngineKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case elevenLabs
    case google
    case gemini
    case polly
    case azure
    case deepgram
    case cartesia
    case inworld
    /// Any server that speaks the Open TTS Contract.
    case server
    /// Models downloaded to the device and run on it.
    case local
    // Added later; the raw values are stored, so cases are only ever appended.
    case openAI
    case groq
    case xAI
    case rime
    case hume
    case lmnt
    case fishAudio
    case miniMax
    case speechify
    case resemble
    case neuphonic
    case sarvam
    /// LiveKit Inference, the gateway to several providers with the user's own LiveKit Cloud key and secret.
    case liveKit

    public var id: String { rawValue }
}

public extension EngineKind {
    /// Voices by service from stored JSON, skipping services and voices this version does not know (written by a
    /// newer version on another device, for example) instead of failing on them. Reads both the keyed form and
    /// the list form `[key, value, key, value]` that `JSONEncoder` writes for a dictionary with these keys.
    static func tolerantVoiceMap(from data: Data) -> [EngineKind: [VoiceInfo]] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        var result: [EngineKind: [VoiceInfo]] = [:]
        func add(_ key: Any, _ value: Any) {
            guard let raw = key as? String, let kind = EngineKind(rawValue: raw), let list = value as? [Any] else { return }
            result[kind, default: []] += tolerantVoices(list)
        }
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary { add(key, value) }
        } else if let list = object as? [Any] {
            var index = 0
            while index + 1 < list.count {
                add(list[index], list[index + 1])
                index += 2
            }
        }
        return result
    }

    /// Voices from a decoded JSON list, skipping the ones that do not decode.
    static func tolerantVoices(_ list: [Any]) -> [VoiceInfo] {
        list.compactMap { item in
            guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
            return try? JSONDecoder().decode(VoiceInfo.self, from: data)
        }
    }

    /// Voices from stored JSON (a list of voices), skipping the ones that do not decode.
    static func tolerantVoices(from data: Data) -> [VoiceInfo] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        return tolerantVoices(list)
    }
}

/// What a voice service needs to be reached: the key and, for some, a region, an address or a second key.
/// Stored only in the Keychain by the app; passed to an engine for each call.
public struct Credentials: Sendable, Hashable, Codable {
    /// The API key, the token or the secret access key.
    public var key: String
    /// The AWS access key id.
    public var keyID: String
    /// A region (AWS, Azure) or a regional host name (ElevenLabs residency).
    public var region: String
    /// The base address of a server.
    public var address: String

    public init(key: String = "", keyID: String = "", region: String = "", address: String = "") {
        self.key = key
        self.keyID = keyID
        self.region = region
        self.address = address
    }
}

/// One voice an engine offers.
public struct VoiceInfo: Sendable, Hashable, Codable, Identifiable {
    public var engine: EngineKind
    /// The engine's own id for the voice.
    public var voiceID: String
    public var name: String
    /// BCP 47 tags the voice speaks, such as "uk-UA" or "en"; empty when it speaks many and says not which.
    public var languages: [String]
    /// A short line under the name: quality, gender, model.
    public var detail: String
    /// An address of a short sample to hear the voice, when the engine has one.
    public var preview: URL?
    /// The engine's model or engine family to use with the voice (ElevenLabs model, Polly engine, Google voice type).
    public var model: String
    /// True when the engine reports where each word is said, so the text can follow word by word.
    public var timings: Bool

    /// Stable across launches: engine, voice and model.
    public var id: String { "\(engine.rawValue):\(voiceID)" + (model.isEmpty ? "" : "@\(model)") }

    public init(engine: EngineKind, voiceID: String, name: String, languages: [String], detail: String = "",
                preview: URL? = nil, model: String = "", timings: Bool = false) {
        self.engine = engine
        self.voiceID = voiceID
        self.name = name
        self.languages = languages
        self.detail = detail
        self.preview = preview
        self.model = model
        self.timings = timings
    }

    /// True when the voice speaks a language: the same tag, or the same language in any region.
    public func speaks(_ language: String) -> Bool {
        guard !languages.isEmpty else { return true }
        let wanted = LanguageTag.base(language)
        return languages.contains { LanguageTag.base($0) == wanted }
    }
}

public enum LanguageTag {
    /// "uk-UA" → "uk", "pt_BR" → "pt".
    public static func base(_ tag: String) -> String {
        String(tag.lowercased().prefix { $0 != "-" && $0 != "_" })
    }
}

/// What to say and how.
public struct SynthesisRequest: Sendable, Hashable {
    /// The words exactly as they are to be said.
    public var text: String
    public var voice: VoiceInfo
    /// The language of the text, a BCP 47 tag.
    public var language: String
    /// Pitch in steps from -5 to 5; engines that cannot change it ignore it.
    public var pitch: Int
    /// The text just before and after, for engines that use it to keep the tone across requests. Not said.
    public var previousText: String
    public var nextText: String

    public init(text: String, voice: VoiceInfo, language: String, pitch: Int = 0, previousText: String = "", nextText: String = "") {
        self.text = text
        self.voice = voice
        self.language = language
        self.pitch = pitch
        self.previousText = previousText
        self.nextText = nextText
    }
}

/// Where a word is said in a clip. The place is in UTF-16 units of the request's text.
public struct WordTiming: Sendable, Hashable, Codable {
    public var offset: Int
    public var length: Int
    /// Seconds from the start of the clip.
    public var start: Double
    public var end: Double

    public init(offset: Int, length: Int, start: Double, end: Double) {
        self.offset = offset
        self.length = length
        self.start = start
        self.end = end
    }
}

/// Speech for one request: audio a player can open, and the words' times when the engine gave them.
public struct SpeechClip: Sendable, Hashable, Codable {
    public var audio: Data
    /// The file type of `audio`: "mp3", "wav", "m4a".
    public var format: String
    public var timings: [WordTiming]
    /// Another voice than the one asked for said it: a gateway's fallback, for example. The cache keeps the clip
    /// under this voice, so the voice asked for is not answered with it later.
    public var spokenBy: VoiceInfo?

    public init(audio: Data, format: String, timings: [WordTiming] = [], spokenBy: VoiceInfo? = nil) {
        self.audio = audio
        self.format = format
        self.timings = timings
        self.spokenBy = spokenBy
    }
}

/// The seconds of a `Retry-After` header given in seconds. A value that is not a finite number of seconds, zero
/// or more, is not one ("inf", "nan", a date): nil.
public func retryAfterSeconds(_ value: String) -> Double? {
    guard let seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds >= 0 else { return nil }
    return seconds
}

/// The state of a service after a key check.
public struct ServiceStatus: Sendable, Hashable {
    /// True when the key works.
    public var ok: Bool
    /// A short line for the user: "Key works", "12,400 of 30,000 characters left", or what is wrong.
    public var message: String

    public init(ok: Bool, message: String) {
        self.ok = ok
        self.message = message
    }
}

public enum EngineError: Error, Sendable, Hashable, LocalizedError {
    /// The key is missing or the service refused it.
    case unauthorized(String)
    /// The service asks to wait; the value is how many seconds, when it said.
    case rateLimited(Double?)
    /// The text is too long for one request, or another error the service explained.
    case service(Int, String)
    /// The answer could not be read.
    case badResponse(String)
    case notConfigured
    /// The engine cannot do this (yet).
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized(let message): message.isEmpty ? String(localized: "The service did not accept the key.", bundle: .main) : message
        case .rateLimited: String(localized: "The service asks to wait a moment.", bundle: .main)
        case .service(let code, let message): message.isEmpty ? String(localized: "The service answered with error \(code).", bundle: .main) : message
        case .badResponse(let message):
            message.isEmpty ? String(localized: "The service's answer could not be read.", bundle: .main)
                            : String(localized: "The service's answer could not be read. \(message)", bundle: .main)
        case .notConfigured: String(localized: "The service is not set up yet.", bundle: .main)
        case .unsupported(let message): message.isEmpty ? String(localized: "The service cannot do this yet.", bundle: .main) : message
        }
    }
}

/// A speech service reached over the network. Each engine is a small value that builds requests and reads
/// answers; the transport is passed in, so the engines can be tried without the network.
public protocol CloudEngine: Sendable {
    var kind: EngineKind { get }
    /// The longest text one request may carry, in characters.
    var maxCharacters: Int { get }
    /// Checks the key cheaply and says how the account stands.
    func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus
    /// Every voice the account can use.
    func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo]
    func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip
}

/// Sends a request and returns the body and the response. URLSession in the app; a stand-in in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw EngineError.badResponse("Not an HTTP answer.") }
        return (data, http)
    }
}

public extension HTTPTransport {
    /// Sends a request and turns the common failures into `EngineError`: 401 and 403, 429 with its wait, and other
    /// codes with the message the service gave, read from the usual places in a JSON body.
    func checked(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(request)
        return try Self.checkStatus(data: data, response: response)
    }

    /// Checks an HTTP response already received and turns non-2xx statuses into `EngineError`.
    @discardableResult
    static func checkStatus(data: Data, response: HTTPURLResponse) throws -> (Data, HTTPURLResponse) {
        switch response.statusCode {
        case 200..<300:
            return (data, response)
        case 401, 403:
            throw EngineError.unauthorized(message(in: data))
        case 429:
            let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds)
            throw EngineError.rateLimited(wait)
        default:
            throw EngineError.service(response.statusCode, message(in: data))
        }
    }

    /// The error message in a JSON body: `error`, `error.message`, `message`, `detail`, `detail.message`.
    static func message(in data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data.prefix(300), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        for key in ["error", "message", "detail", "Message", "err_msg"] {
            if let text = object[key] as? String { return text }
            if let inner = object[key] as? [String: Any], let text = inner["message"] as? String ?? inner["Message"] as? String { return text }
            if let list = object[key] as? [[String: Any]], let text = list.first?["msg"] as? String ?? list.first?["message"] as? String { return text }
        }
        return ""
    }
}
