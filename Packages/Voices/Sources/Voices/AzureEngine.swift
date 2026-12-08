import Foundation

/// Azure AI Speech, reached with the user's own resource key. `Credentials.key` is the subscription key and
/// `Credentials.region` the resource's region, such as "westeurope". The plain web interface gives the sound only,
/// so the text follows these voices sentence by sentence, not word by word.
public struct AzureEngine: CloudEngine {
    public var kind: EngineKind { .azure }
    public var maxCharacters: Int { 3000 }
    /// The audio Azure is asked for.
    public static let outputFormat = "audio-24khz-96kbitrate-mono-mp3"

    public init() {}

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let list = try await voices(credentials, transport: transport)
        return ServiceStatus(ok: true, message: "Key works, \(list.count) voices")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let (key, region) = try Self.account(credentials)
        guard let url = URL(string: "https://\(region).tts.speech.microsoft.com/cognitiveservices/voices/list") else {
            throw EngineError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("JustReadListen", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await Self.send(request, transport: transport)
        guard let list = try? JSONDecoder().decode([Voice].self, from: data) else {
            throw EngineError.badResponse("The voice list was not in the expected form.")
        }
        return list.compactMap(Self.voice)
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let (key, region) = try Self.account(credentials)
        guard let url = URL(string: "https://\(region).tts.speech.microsoft.com/cognitiveservices/v1") else {
            throw EngineError.notConfigured
        }
        var http = URLRequest(url: url)
        http.httpMethod = "POST"
        http.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        http.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        http.setValue(Self.outputFormat, forHTTPHeaderField: "X-Microsoft-OutputFormat")
        http.setValue("JustReadListen", forHTTPHeaderField: "User-Agent")
        http.httpBody = Data(Self.ssml(for: request).utf8)
        let (audio, _) = try await Self.send(http, transport: transport)
        guard !audio.isEmpty else { throw EngineError.badResponse("The answer had no sound.") }
        return SpeechClip(audio: audio, format: "mp3")
    }

    // MARK: - SSML

    /// The text inside a voice, with the pitch moved by ten percent a step. HD voices do not take a pitch. A voice
    /// that speaks several languages is told which one the text is in, when it is one of its own, so it does not
    /// read a German line with an English accent.
    public static func ssml(for request: SynthesisRequest) -> String {
        let language = request.language.isEmpty ? (request.voice.languages.first ?? "en-US") : request.language
        var body = escape(request.text)
        let pitch = max(-5, min(5, request.pitch))
        if pitch != 0, !isHD(request.voice) {
            body = "<prosody pitch='\(pitch > 0 ? "+" : "")\(pitch * 10)%'>\(body)</prosody>"
        }
        if let other = otherLanguage(for: request) {
            body = "<lang xml:lang='\(escape(other))'>\(body)</lang>"
        }
        return "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(escape(language))'>"
            + "<voice name='\(escape(request.voice.voiceID))'>\(body)</voice></speak>"
    }

    /// One of the voice's further languages that the text is in, or nil when the text is in its main language.
    static func otherLanguage(for request: SynthesisRequest) -> String? {
        let languages = request.voice.languages
        guard languages.count > 1, !request.language.isEmpty else { return nil }
        let main = languages[0]
        if main.caseInsensitiveCompare(request.language) == .orderedSame { return nil }
        let others = languages.dropFirst()
        if let exact = others.first(where: { $0.caseInsensitiveCompare(request.language) == .orderedSame }) { return exact }
        let wanted = LanguageTag.base(request.language)
        if LanguageTag.base(main) == wanted { return nil }
        return others.first { LanguageTag.base($0) == wanted }
    }

    /// The text made safe to put inside SSML. It goes one code point at a time, so a mark such as "<" stays escaped
    /// even when a combining accent follows it, and control characters XML does not allow (a form feed in an old
    /// text file, say) are left out instead of making Azure refuse the whole request.
    public static func escape(_ text: String) -> String {
        XMLEscaping.escape(text, invalidControlReplacement: "")
    }

    static func isHD(_ voice: VoiceInfo) -> Bool {
        voice.model == "hd" || voice.voiceID.contains(":DragonHD")
    }

    // MARK: - Voices

    struct Voice: Decodable {
        var shortName: String
        var displayName: String?
        var localName: String?
        var gender: String?
        var locale: String?
        var secondaryLocaleList: [String]?
        var voiceType: String?
        var status: String?

        enum CodingKeys: String, CodingKey {
            case shortName = "ShortName"
            case displayName = "DisplayName"
            case localName = "LocalName"
            case gender = "Gender"
            case locale = "Locale"
            case secondaryLocaleList = "SecondaryLocaleList"
            case voiceType = "VoiceType"
            case status = "Status"
        }
    }

    static func voice(_ voice: Voice) -> VoiceInfo? {
        guard !voice.shortName.isEmpty else { return nil }
        let hd = voice.shortName.contains(":DragonHD")
        var name = voice.displayName ?? voice.shortName
        if let local = voice.localName, !local.isEmpty, local != name { name += " (\(local))" }
        var languages: [String] = []
        for code in [voice.locale].compactMap({ $0 }) + (voice.secondaryLocaleList ?? []) where !code.isEmpty && !languages.contains(code) {
            languages.append(code)
        }
        let detail = [voice.gender, hd ? "HD" : voice.voiceType].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return VoiceInfo(engine: .azure, voiceID: voice.shortName, name: name, languages: languages, detail: detail,
                         model: hd ? "hd" : "neural", timings: false)
    }

    // MARK: - Requests

    static func account(_ credentials: Credentials) throws -> (key: String, region: String) {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = credentials.region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, !region.isEmpty, region.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw EngineError.notConfigured
        }
        return (key, region)
    }

    /// Sends a request; a refused key also names the region, since a key only works in its own region.
    static func send(_ request: URLRequest, transport: any HTTPTransport) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.checked(request)
        } catch EngineError.unauthorized(let message) {
            throw EngineError.unauthorized(message.isEmpty ? "The key or the region is wrong." : message)
        }
    }
}
