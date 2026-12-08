import Foundation

/// Deepgram Aura-2 voices. Deepgram gives no word times, so the text follows sentence by sentence (or by an
/// estimate). The audio comes back as a 24 kHz WAV, which plays everywhere and sounds better than Deepgram's mp3,
/// which is held to 48 kbps.
public struct DeepgramEngine: CloudEngine {
    public var kind: EngineKind { .deepgram }
    /// Deepgram refuses longer text with 413.
    public var maxCharacters: Int { 2000 }

    public static let host = URL(string: "https://api.deepgram.com")!
    public static let sampleRate = 24000

    public init() {}

    /// Lists the projects of the key: free, and refused with 401 when the key is wrong. A key limited to speech
    /// may not read projects (403) and still speaks, so that counts as a working key.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let request = try Self.request(path: "/v1/projects", credentials: credentials)
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200..<300, 403:
            return ServiceStatus(ok: true, message: "Key works")
        default:
            try URLSessionTransport.checkStatus(data: data, response: response)
            return ServiceStatus(ok: true, message: "Key works")
        }
    }

    /// Deepgram has no voice list for speech, so the voices are the published Aura-2 models.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        Self.catalog.map { entry in
            VoiceInfo(engine: .deepgram, voiceID: entry.id, name: Self.displayName(entry.id), languages: [Self.tag(entry.locale)],
                      detail: "\(entry.gender == "F" ? "Feminine" : "Masculine") · \(entry.traits)")
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let model = request.voice.voiceID.isEmpty ? "aura-2-thalia-en" : request.voice.voiceID
        var urlRequest = try Self.request(path: "/v1/speak", query: [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "container", value: "wav"),
            URLQueryItem(name: "sample_rate", value: String(Self.sampleRate)),
        ], credentials: credentials)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("audio/wav", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONEncoder().encode(["text": request.text])
        let (data, response) = try await transport.checked(urlRequest)
        if data.prefix(4) == Data("RIFF".utf8) {
            return SpeechClip(audio: data, format: "wav")
        }
        // Without a header the bytes are the bare samples; wrap them so a player can open them.
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? ""
        guard !data.isEmpty, !type.contains("json") else { throw EngineError.badResponse("No audio in the answer.") }
        return SpeechClip(audio: Audio.wav(pcm16: data, sampleRate: Self.sampleRate), format: "wav")
    }

    static func request(path: String, query: [URLQueryItem] = [], credentials: Credentials) throws -> URLRequest {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents(url: host.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// "aura-2-thalia-en" → "Thalia".
    static func displayName(_ id: String) -> String {
        let parts = id.split(separator: "-")
        guard parts.count >= 4 else { return id }
        return parts[2].prefix(1).uppercased() + parts[2].dropFirst()
    }

    /// "en-us" → "en-US"; "es-419" stays.
    static func tag(_ locale: String) -> String {
        let parts = locale.split(separator: "-")
        guard parts.count == 2, parts[1].count == 2 else { return locale }
        return "\(parts[0])-\(parts[1].uppercased())"
    }

    /// The Aura-2 voices: model, locale, F or M, and how they sound.
    static let catalog: [(id: String, locale: String, gender: String, traits: String)] = [
        ("aura-2-amalthea-en", "en-ph", "F", "engaging, natural, cheerful"),
        ("aura-2-andromeda-en", "en-us", "F", "casual, expressive, comfortable"),
        ("aura-2-apollo-en", "en-us", "M", "confident, comfortable, casual"),
        ("aura-2-arcas-en", "en-us", "M", "natural, smooth, clear"),
        ("aura-2-aries-en", "en-us", "M", "warm, energetic, caring"),
        ("aura-2-asteria-en", "en-us", "F", "clear, confident, knowledgeable"),
        ("aura-2-athena-en", "en-us", "F", "calm, smooth, professional"),
        ("aura-2-atlas-en", "en-us", "M", "enthusiastic, confident, friendly"),
        ("aura-2-aurora-en", "en-us", "F", "cheerful, expressive, energetic"),
        ("aura-2-callista-en", "en-us", "F", "clear, energetic, professional"),
        ("aura-2-cora-en", "en-us", "F", "smooth, melodic, caring"),
        ("aura-2-cordelia-en", "en-us", "F", "approachable, warm, polite"),
        ("aura-2-delia-en", "en-us", "F", "casual, friendly, breathy"),
        ("aura-2-draco-en", "en-gb", "M", "warm, approachable, baritone"),
        ("aura-2-electra-en", "en-us", "F", "professional, engaging, knowledgeable"),
        ("aura-2-harmonia-en", "en-us", "F", "empathetic, clear, calm"),
        ("aura-2-helena-en", "en-us", "F", "caring, natural, raspy"),
        ("aura-2-hera-en", "en-us", "F", "smooth, warm, professional"),
        ("aura-2-hermes-en", "en-us", "M", "expressive, engaging, professional"),
        ("aura-2-hyperion-en", "en-au", "M", "caring, warm, empathetic"),
        ("aura-2-iris-en", "en-us", "F", "cheerful, positive, approachable"),
        ("aura-2-janus-en", "en-us", "F", "southern, smooth, trustworthy"),
        ("aura-2-juno-en", "en-us", "F", "natural, engaging, breathy"),
        ("aura-2-jupiter-en", "en-us", "M", "expressive, knowledgeable, baritone"),
        ("aura-2-luna-en", "en-us", "F", "friendly, natural, engaging"),
        ("aura-2-mars-en", "en-us", "M", "smooth, patient, baritone"),
        ("aura-2-minerva-en", "en-us", "F", "positive, friendly, natural"),
        ("aura-2-neptune-en", "en-us", "M", "professional, patient, polite"),
        ("aura-2-odysseus-en", "en-us", "M", "calm, smooth, professional"),
        ("aura-2-ophelia-en", "en-us", "F", "expressive, enthusiastic, cheerful"),
        ("aura-2-orion-en", "en-us", "M", "approachable, calm, polite"),
        ("aura-2-orpheus-en", "en-us", "M", "professional, clear, trustworthy"),
        ("aura-2-pandora-en", "en-gb", "F", "smooth, calm, melodic"),
        ("aura-2-phoebe-en", "en-us", "F", "energetic, warm, casual"),
        ("aura-2-pluto-en", "en-us", "M", "smooth, calm, empathetic"),
        ("aura-2-saturn-en", "en-us", "M", "knowledgeable, confident, baritone"),
        ("aura-2-selene-en", "en-us", "F", "expressive, engaging, energetic"),
        ("aura-2-thalia-en", "en-us", "F", "clear, confident, energetic"),
        ("aura-2-theia-en", "en-au", "F", "expressive, polite, sincere"),
        ("aura-2-vesta-en", "en-us", "F", "natural, expressive, empathetic"),
        ("aura-2-zeus-en", "en-us", "M", "deep, trustworthy, smooth"),
        ("aura-2-sirio-es", "es-mx", "M", "calm, professional, baritone"),
        ("aura-2-nestor-es", "es-es", "M", "calm, professional, clear"),
        ("aura-2-carina-es", "es-es", "F", "professional, raspy, energetic"),
        ("aura-2-celeste-es", "es-co", "F", "clear, energetic, friendly"),
        ("aura-2-alvaro-es", "es-es", "M", "calm, professional, clear"),
        ("aura-2-diana-es", "es-es", "F", "professional, confident, expressive"),
        ("aura-2-aquila-es", "es-419", "M", "expressive, enthusiastic, confident"),
        ("aura-2-selena-es", "es-419", "F", "approachable, casual, friendly"),
        ("aura-2-estrella-es", "es-mx", "F", "approachable, natural, calm"),
        ("aura-2-javier-es", "es-mx", "M", "approachable, professional, friendly"),
        ("aura-2-agustina-es", "es-es", "F", "calm, clear, expressive"),
        ("aura-2-antonia-es", "es-ar", "F", "approachable, enthusiastic, friendly"),
        ("aura-2-gloria-es", "es-co", "F", "casual, clear, expressive"),
        ("aura-2-luciano-es", "es-mx", "M", "charismatic, cheerful, energetic"),
        ("aura-2-olivia-es", "es-mx", "F", "breathy, calm, warm"),
        ("aura-2-silvia-es", "es-es", "F", "charismatic, clear, warm"),
        ("aura-2-valerio-es", "es-mx", "M", "deep, knowledgeable, polite"),
        ("aura-2-beatrix-nl", "nl-nl", "F", "cheerful, warm, trustworthy"),
        ("aura-2-daphne-nl", "nl-nl", "F", "calm, clear, confident"),
        ("aura-2-cornelia-nl", "nl-nl", "F", "approachable, friendly, polite"),
        ("aura-2-sander-nl", "nl-nl", "M", "calm, deep, professional"),
        ("aura-2-hestia-nl", "nl-nl", "F", "caring, friendly, knowledgeable"),
        ("aura-2-lars-nl", "nl-nl", "M", "breathy, casual, sincere"),
        ("aura-2-roman-nl", "nl-nl", "M", "calm, casual, patient"),
        ("aura-2-rhea-nl", "nl-nl", "F", "caring, warm, smooth"),
        ("aura-2-leda-nl", "nl-nl", "F", "caring, empathetic, friendly"),
        ("aura-2-agathe-fr", "fr-fr", "F", "charismatic, cheerful, natural"),
        ("aura-2-hector-fr", "fr-fr", "M", "confident, empathetic, patient"),
        ("aura-2-elara-de", "de-de", "F", "calm, clear, natural"),
        ("aura-2-aurelia-de", "de-de", "F", "approachable, natural, sincere"),
        ("aura-2-lara-de", "de-de", "F", "caring, cheerful, warm"),
        ("aura-2-julius-de", "de-de", "M", "casual, cheerful, friendly"),
        ("aura-2-fabian-de", "de-de", "M", "confident, knowledgeable, professional"),
        ("aura-2-kara-de", "de-de", "F", "caring, empathetic, warm"),
        ("aura-2-viktoria-de", "de-de", "F", "charismatic, cheerful, friendly"),
        ("aura-2-melia-it", "it-it", "F", "clear, engaging, friendly"),
        ("aura-2-elio-it", "it-it", "M", "calm, smooth, trustworthy"),
        ("aura-2-flavio-it", "it-it", "M", "confident, deep, trustworthy"),
        ("aura-2-maia-it", "it-it", "F", "caring, energetic, warm"),
        ("aura-2-cinzia-it", "it-it", "F", "approachable, friendly, warm"),
        ("aura-2-cesare-it", "it-it", "M", "clear, knowledgeable, natural"),
        ("aura-2-livia-it", "it-it", "F", "approachable, cheerful, clear"),
        ("aura-2-dionisio-it", "it-it", "M", "confident, friendly, melodic"),
        ("aura-2-demetra-it", "it-it", "F", "calm, comfortable, patient"),
        ("aura-2-uzume-ja", "ja-jp", "F", "approachable, clear, professional"),
        ("aura-2-ebisu-ja", "ja-jp", "M", "calm, deep, patient"),
        ("aura-2-fujin-ja", "ja-jp", "M", "calm, confident, professional"),
        ("aura-2-izanami-ja", "ja-jp", "F", "approachable, clear, professional"),
        ("aura-2-ama-ja", "ja-jp", "F", "casual, confident, natural"),
    ]
}
