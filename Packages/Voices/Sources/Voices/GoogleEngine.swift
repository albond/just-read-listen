import Foundation

/// Google Cloud Text-to-Speech with an API key. Standard, WaveNet and Neural2 voices report where each word starts
/// through marks placed before the words; the other voice types read the text without word times.
public struct GoogleEngine: CloudEngine {
    public static let host = "texttospeech.googleapis.com"
    /// One request may carry this many bytes of text or SSML.
    public static let byteLimit = 5000

    public var kind: EngineKind { .google }
    /// Plain text up to this length fits; with word marks the engine splits it further on its own.
    public var maxCharacters: Int { 1500 }

    public init() {}

    // MARK: Voice types

    /// The voice type in a voice name: "en-US-Neural2-A" → "Neural2", "en-US-Chirp3-HD-Achernar" → "Chirp3-HD".
    public static func voiceType(of name: String) -> String {
        let parts = name.split(separator: "-").map(String.init)
        guard parts.count > 3 else { return parts.count == 3 ? parts[2] : "" }
        return parts[2..<(parts.count - 1)].joined(separator: "-")
    }

    /// True for the voice types that honour marks in SSML, so each word's start can be told.
    public static func reportsTimings(_ type: String) -> Bool {
        ["standard", "wavenet", "neural2"].contains(type.lowercased())
    }

    /// True for the voice types that take a pitch change.
    public static func takesPitch(_ type: String) -> Bool {
        let lower = type.lowercased()
        return !(lower.hasPrefix("chirp") || lower.hasPrefix("studio") || lower.hasPrefix("journey"))
    }

    private static func displayName(of type: String) -> String {
        type.lowercased() == "wavenet" ? "WaveNet" : type
    }

    // MARK: Account

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let list = try await voices(credentials, transport: transport)
        return ServiceStatus(ok: true, message: list.count == 1 ? "Key works, 1 voice" : "Key works, \(list.count) voices")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let request = try makeRequest("/v1/voices", credentials: credentials)
        let (data, _) = try await Self.send(request, transport: transport)
        let list: VoiceList
        do {
            list = try JSONDecoder().decode(VoiceList.self, from: data)
        } catch {
            throw EngineError.badResponse("The voice list could not be read.")
        }
        return (list.voices ?? []).compactMap { voice in
            guard let name = voice.name, !name.isEmpty else { return nil }
            let type = Self.voiceType(of: name)
            let gender = voice.ssmlGender.flatMap { $0 == "SSML_VOICE_GENDER_UNSPECIFIED" || $0 == "NEUTRAL" ? nil : $0.capitalized }
            let detail = [Self.displayName(of: type), gender].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return VoiceInfo(engine: .google, voiceID: name, name: name, languages: voice.languageCodes ?? [], detail: detail,
                             model: type, timings: Self.reportsTimings(type))
        }
    }

    // MARK: Speech

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let type = request.voice.model.isEmpty ? Self.voiceType(of: request.voice.voiceID) : request.voice.model
        let language = request.voice.languages.first ?? (request.language.isEmpty ? Self.languageCode(of: request.voice.voiceID) : request.language)
        let pitch = Self.takesPitch(type) && request.pitch != 0 ? Double(max(-5, min(5, request.pitch)) * 2) : nil

        guard Self.reportsTimings(type) else {
            let body = SpeechBody(input: .init(text: request.text), voice: .init(languageCode: language, name: request.voice.voiceID),
                                  audioConfig: .init(audioEncoding: "MP3", pitch: pitch))
            let answer = try await speak(body, credentials: credentials, transport: transport)
            return SpeechClip(audio: answer.audio, format: "mp3")
        }

        // Each piece is said on its own with a mark before every word; the pieces' sound is joined into one clip.
        let words = Self.words(in: request.text)
        guard !words.isEmpty else {
            // Only signs and spaces: nothing to mark, so the text is said as it is, in the same format.
            let body = SpeechBody(input: .init(ssml: Self.ssml(for: request.text, words: [], piece: [])),
                                  voice: .init(languageCode: language, name: request.voice.voiceID),
                                  audioConfig: .init(audioEncoding: "LINEAR16", pitch: pitch))
            let answer = try await speak(body, credentials: credentials, transport: transport)
            return SpeechClip(audio: answer.audio, format: "wav")
        }
        let pieces = Self.pieces(of: request.text, words: words)
        var pcm = Data()
        var format: Audio.WAVHeader?
        var timings: [WordTiming] = []
        for piece in pieces {
            let ssml = Self.ssml(for: request.text, words: words, piece: piece)
            let body = SpeechBody(input: .init(ssml: ssml), voice: .init(languageCode: language, name: request.voice.voiceID),
                                  audioConfig: .init(audioEncoding: "LINEAR16", pitch: pitch), enableTimePointing: ["SSML_MARK"])
            let answer = try await speak(body, credentials: credentials, transport: transport)
            guard let wave = Audio.WAVHeader(answer.audio) else { throw EngineError.badResponse("The speech was not a WAV file.") }
            if let format, format.sampleRate != wave.sampleRate || format.channels != wave.channels {
                throw EngineError.badResponse("The pieces of speech came in different formats.")
            }
            let startOfPiece = format.map { Double(pcm.count) / Double($0.byteRate) } ?? 0
            format = wave
            let samples = answer.audio.subdata(in: wave.dataRange)
            pcm.append(samples)
            let duration = Double(samples.count) / Double(wave.byteRate)

            var marks: [Int: Double] = [:]
            for point in answer.timepoints {
                guard let name = point.markName, name.hasPrefix("w"), let index = Int(name.dropFirst()), let time = point.timeSeconds else { continue }
                marks[index] = time
            }
            let placed = piece.filter { marks[$0] != nil }
            for (position, index) in placed.enumerated() {
                guard let start = marks[index] else { continue }
                let end = position + 1 < placed.count ? (marks[placed[position + 1]] ?? duration) : duration
                let range = words[index]
                timings.append(WordTiming(offset: range.location, length: range.length,
                                          start: startOfPiece + start, end: startOfPiece + max(start, end)))
            }
        }
        guard let format else { throw EngineError.badResponse("There was no text to say.") }
        return SpeechClip(audio: Audio.wav(pcm16: pcm, sampleRate: format.sampleRate, channels: format.channels),
                          format: "wav", timings: timings)
    }

    private func speak(_ body: SpeechBody, credentials: Credentials, transport: any HTTPTransport) async throws -> (audio: Data, timepoints: [Timepoint]) {
        var request = try makeRequest("/v1beta1/text:synthesize", credentials: credentials)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, _) = try await Self.send(request, transport: transport)
        let answer: SpeechAnswer
        do {
            answer = try JSONDecoder().decode(SpeechAnswer.self, from: data)
        } catch {
            throw EngineError.badResponse("The speech could not be read.")
        }
        guard let content = answer.audioContent, let audio = Data(base64Encoded: content), !audio.isEmpty else {
            throw EngineError.badResponse("The speech came without audio.")
        }
        return (audio, answer.timepoints ?? [])
    }

    // MARK: Text

    /// The words of the text as ranges in its UTF-16 units.
    static func words(in text: String) -> [NSRange] {
        let source = text as NSString
        var words: [NSRange] = []
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            words.append(range)
        }
        return words
    }

    /// Characters that SSML would read as markup, written as entities. Control characters that XML does not
    /// allow at all, such as a page break in a book, become spaces, so the SSML stays valid.
    public static func escapeXML(_ text: String) -> String {
        XMLEscaping.escape(text, invalidControlReplacement: " ")
    }

    /// The language in a voice name: "en-US-Neural2-A" → "en-US".
    static func languageCode(of name: String) -> String {
        name.split(separator: "-").prefix(2).joined(separator: "-")
    }

    private static func mark(_ index: Int) -> String { "<mark name=\"w\(index)\"/>" }

    /// The part of the text that goes with a word: the word and what follows it up to the next word.
    /// The first word of the text also carries what comes before it.
    private static func span(of index: Int, words: [NSRange], length: Int) -> NSRange {
        let start = index == 0 ? 0 : words[index].location
        let end = index + 1 < words.count ? words[index + 1].location : length
        return NSRange(location: start, length: end - start)
    }

    /// The SSML for some of the words: the text as written, with a mark before each word.
    static func ssml(for text: String, words: [NSRange], piece: [Int]) -> String {
        let source = text as NSString
        guard let first = piece.first else { return "<speak>\(escapeXML(text))</speak>" }
        var result = "<speak>"
        if first == 0, words[0].location > 0 {
            result += escapeXML(source.substring(with: NSRange(location: 0, length: words[0].location)))
        }
        for index in piece {
            let word = words[index]
            let end = index + 1 < words.count ? words[index + 1].location : source.length
            result += mark(index)
            result += escapeXML(source.substring(with: NSRange(location: word.location, length: end - word.location)))
        }
        return result + "</speak>"
    }

    /// The words split into pieces whose SSML fits one request, cut at the end of a sentence when one is near.
    static func pieces(of text: String, words: [NSRange], limit: Int = GoogleEngine.byteLimit) -> [[Int]] {
        guard !words.isEmpty else { return [] }
        let source = text as NSString
        let frame = "<speak></speak>".utf8.count
        // Keep some room below the limit, so the service never sees a request at its very edge.
        let budget = max(200, limit - frame - 100)
        let cost = words.indices.map { index in
            mark(index).utf8.count + escapeXML(source.substring(with: span(of: index, words: words, length: source.length))).utf8.count
        }
        let endsSentence = words.indices.map { index -> Bool in
            let range = span(of: index, words: words, length: source.length)
            let tail = source.substring(with: NSRange(location: NSMaxRange(words[index]), length: NSMaxRange(range) - NSMaxRange(words[index])))
            return tail.contains { ".!?…;:\n".contains($0) }
        }
        var pieces: [[Int]] = []
        var current: [Int] = []
        var used = 0
        for index in words.indices {
            // A cut may leave a long tail behind, so cut again until the next word fits.
            while !current.isEmpty, used + cost[index] > budget {
                // Go back to the last sentence end in the second half of the piece, if there is one.
                var cut = current.count
                if let last = current.lastIndex(where: { endsSentence[$0] }), last + 1 >= current.count / 2 {
                    cut = last + 1
                }
                pieces.append(Array(current[..<cut]))
                current = Array(current[cut...])
                used = current.reduce(0) { $0 + cost[$1] }
            }
            current.append(index)
            used += cost[index]
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    // MARK: Requests

    private func makeRequest(_ path: String, credentials: Credentials) throws -> URLRequest {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.host
        components.path = path
        guard let url = components.url else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Sends a request; Google answers a wrong key with 400, which is told to the user as a key problem.
    static func send(_ request: URLRequest, transport: any HTTPTransport) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.checked(request)
        } catch EngineError.service(400, let message) where message.localizedCaseInsensitiveContains("API key") {
            throw EngineError.unauthorized(message)
        }
    }

    // MARK: Wire types

    private struct VoiceList: Decodable {
        var voices: [Voice]?
    }

    private struct Voice: Decodable {
        var name: String?
        var languageCodes: [String]?
        var ssmlGender: String?
    }

    private struct SpeechBody: Encodable {
        struct Input: Encodable {
            var text: String?
            var ssml: String?
        }
        struct Voice: Encodable {
            var languageCode: String
            var name: String
        }
        struct AudioConfig: Encodable {
            var audioEncoding: String
            var pitch: Double?
        }
        var input: Input
        var voice: Voice
        var audioConfig: AudioConfig
        var enableTimePointing: [String]?
    }

    private struct SpeechAnswer: Decodable {
        var audioContent: String?
        var timepoints: [Timepoint]?
    }

    private struct Timepoint: Decodable {
        var markName: String?
        var timeSeconds: Double?
    }
}
