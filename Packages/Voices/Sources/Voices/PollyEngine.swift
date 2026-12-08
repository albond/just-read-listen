import Foundation

/// Amazon Polly, reached with the user's own AWS access key. `Credentials.keyID` is the access key id,
/// `Credentials.key` the secret access key and `Credentials.region` the AWS region (us-east-1 when empty).
/// Every voice but the generative ones also says where each word is, through a second request for speech marks.
public struct PollyEngine: CloudEngine {
    public var kind: EngineKind { .polly }
    /// Polly takes 3000 billed characters a request; a little is kept back for safety.
    public var maxCharacters: Int { 2900 }
    /// Used to sign requests; the current time when nil. Set in tests to get the same signature each time.
    public var clock: (@Sendable () -> Date)?

    /// Engine families in the order a voice uses them when it has several.
    public static let enginePreference = ["neural", "long-form", "generative", "standard"]

    public init(clock: (@Sendable () -> Date)? = nil) {
        self.clock = clock
    }

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let list = try await voices(credentials, transport: transport)
        return ServiceStatus(ok: true, message: "Key works, \(list.count) voices")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        var result: [VoiceInfo] = []
        var nextToken: String?
        var pages = 0
        repeat {
            var query = [URLQueryItem(name: "IncludeAdditionalLanguageCodes", value: "yes")]
            if let nextToken { query.append(URLQueryItem(name: "NextToken", value: nextToken)) }
            let request = try makeRequest(path: "/v1/voices", query: query, body: nil, credentials: credentials)
            let (data, _) = try await Self.send(request, transport: transport)
            guard let page = try? JSONDecoder().decode(VoiceList.self, from: data) else {
                throw EngineError.badResponse("The voice list was not in the expected form.")
            }
            result += page.voices.compactMap(Self.voice)
            nextToken = page.nextToken.flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
        } while nextToken != nil && pages < 20
        return result
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let engine = request.voice.model.isEmpty ? "neural" : request.voice.model
        let language = Self.languageCode(for: request)
        let wantsMarks = request.voice.timings && engine != "generative"

        var audioBody: [String: Any] = ["Text": request.text, "TextType": "text", "VoiceId": request.voice.voiceID, "Engine": engine,
                                        "OutputFormat": "mp3", "SampleRate": "24000"]
        if let language { audioBody["LanguageCode"] = language }
        let audioRequest = try makeRequest(path: "/v1/speech", query: [], body: audioBody, credentials: credentials)

        guard wantsMarks else {
            let (audio, _) = try await Self.send(audioRequest, transport: transport)
            return SpeechClip(audio: audio, format: "mp3")
        }

        var marksBody: [String: Any] = ["Text": request.text, "TextType": "text", "VoiceId": request.voice.voiceID, "Engine": engine,
                                        "OutputFormat": "json", "SpeechMarkTypes": ["word"]]
        if let language { marksBody["LanguageCode"] = language }
        let marksRequest = try makeRequest(path: "/v1/speech", query: [], body: marksBody, credentials: credentials)

        // The sound and the word places are asked for at the same time.
        async let audioAnswer = Self.send(audioRequest, transport: transport)
        async let marksAnswer = Self.send(marksRequest, transport: transport)
        let (audio, _) = try await audioAnswer
        let (marks, _) = try await marksAnswer
        return SpeechClip(audio: audio, format: "mp3", timings: Self.timings(fromMarks: marks, text: request.text))
    }

    // MARK: - Speech marks

    /// Word places from Polly's speech marks: one JSON object a line, with the time in milliseconds and the word's
    /// start and end as UTF-8 byte offsets into the text. A word ends where the next begins; the last one is given
    /// a length guessed from how fast the voice spoke before it.
    public static func timings(fromMarks data: Data, text: String) -> [WordTiming] {
        let decoder = JSONDecoder()
        let marks: [SpeechMark] = data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            guard let mark = try? decoder.decode(SpeechMark.self, from: Data(line)), mark.type == "word" else { return nil }
            return mark
        }
        var result: [WordTiming] = []
        for (index, mark) in marks.enumerated() {
            let offset = Timings.utf16Offset(ofUTF8: max(0, mark.start), in: text)
            let endOffset = Timings.utf16Offset(ofUTF8: max(0, max(mark.start, mark.end)), in: text)
            let start = Double(mark.time) / 1000
            let end: Double
            if index + 1 < marks.count {
                end = max(start, Double(marks[index + 1].time) / 1000)
            } else {
                // Seconds per character so far, or a common speaking pace when there is only one word.
                let pace = offset > 0 && start > 0 ? min(0.2, max(0.04, start / Double(offset))) : 0.07
                end = start + max(0.2, pace * Double(max(1, endOffset - offset)))
            }
            result.append(WordTiming(offset: offset, length: max(0, endOffset - offset), start: start, end: end))
        }
        return result
    }

    struct SpeechMark: Decodable {
        var time: Int
        var type: String
        var start: Int
        var end: Int
    }

    // MARK: - Voices

    struct VoiceList: Decodable {
        var voices: [Voice]
        var nextToken: String?

        enum CodingKeys: String, CodingKey {
            case voices = "Voices"
            case nextToken = "NextToken"
        }
    }

    struct Voice: Decodable {
        var id: String
        var name: String?
        var gender: String?
        var languageCode: String?
        var languageName: String?
        var additionalLanguageCodes: [String]?
        var supportedEngines: [String]?
        var status: String?
        var origin: String?

        enum CodingKeys: String, CodingKey {
            case id = "Id"
            case name = "Name"
            case gender = "Gender"
            case languageCode = "LanguageCode"
            case languageName = "LanguageName"
            case additionalLanguageCodes = "AdditionalLanguageCodes"
            case supportedEngines = "SupportedEngines"
            case status = "Status"
            case origin = "Origin"
        }
    }

    /// One entry per voice, with its best engine. Custom voices that are not ready yet are left out.
    static func voice(_ voice: Voice) -> VoiceInfo? {
        if let status = voice.status, status.lowercased() != "active", !(voice.origin ?? "").lowercased().contains("polly") {
            return nil
        }
        let engines = (voice.supportedEngines ?? []).map { $0.lowercased() }
        guard let engine = enginePreference.first(where: engines.contains) ?? engines.first else { return nil }
        var languages: [String] = []
        for code in [voice.languageCode].compactMap({ $0 }) + (voice.additionalLanguageCodes ?? []) where !languages.contains(code) {
            languages.append(code)
        }
        let detail = [voice.gender, Self.engineLabel(engine), voice.languageName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return VoiceInfo(engine: .polly, voiceID: voice.id, name: voice.name ?? voice.id, languages: languages, detail: detail,
                         model: engine, timings: engine != "generative")
    }

    static func engineLabel(_ engine: String) -> String {
        switch engine {
        case "neural": "Neural"
        case "long-form": "Long-form"
        case "generative": "Generative"
        case "standard": "Standard"
        default: engine
        }
    }

    /// The language to name in the request, only for voices that speak more than one and only one of theirs.
    static func languageCode(for request: SynthesisRequest) -> String? {
        let languages = request.voice.languages
        guard languages.count > 1, !request.language.isEmpty else { return nil }
        if let exact = languages.first(where: { $0.caseInsensitiveCompare(request.language) == .orderedSame }) { return exact }
        let wanted = LanguageTag.base(request.language)
        return languages.first { LanguageTag.base($0) == wanted }
    }

    // MARK: - Requests

    static func region(_ credentials: Credentials) throws -> String {
        let region = credentials.region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if region.isEmpty { return "us-east-1" }
        guard region.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw EngineError.notConfigured }
        return region
    }

    func makeRequest(path: String, query: [URLQueryItem], body: [String: Any]?, credentials: Credentials) throws -> URLRequest {
        let keyID = credentials.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyID.isEmpty, !secret.isEmpty else { throw EngineError.notConfigured }
        let region = try Self.region(credentials)
        var components = URLComponents()
        components.scheme = "https"
        components.host = "polly.\(region).amazonaws.com"
        components.path = path
        if !query.isEmpty {
            // Encoded the same way the signature encodes them, so both agree on the bytes sent.
            components.percentEncodedQuery = query.map { "\(SigV4.encode($0.name))=\(SigV4.encode($0.value ?? ""))" }.joined(separator: "&")
        }
        guard let url = components.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } else {
            request.httpMethod = "GET"
        }
        let signer = SigV4(accessKeyID: keyID, secretKey: secret, region: region, service: "polly")
        return signer.signed(request, date: clock?() ?? Date())
    }

    /// Sends a request and reads Polly's own way of saying "slow down" (400 with ThrottlingException) before the
    /// common failures.
    static func send(_ request: URLRequest, transport: any HTTPTransport) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport.send(request)
        if response.statusCode == 400 || response.statusCode == 429 {
            let type = response.value(forHTTPHeaderField: "x-amzn-ErrorType") ?? ""
            let body = String(data: data.prefix(500), encoding: .utf8) ?? ""
            if type.contains("ThrottlingException") || body.contains("ThrottlingException") {
                let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds)
                throw EngineError.rateLimited(wait)
            }
        }
        return try URLSessionTransport.checkStatus(data: data, response: response)
    }
}
