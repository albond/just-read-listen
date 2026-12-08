// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-hume/livekit/plugins/hume/tts.py (TTS, ChunkedStream._run).
// The key check, the voice list and the mapping of our voices to Hume's voice objects are ours.

import Foundation

/// Hume Octave: `POST /v0/tts/stream/json`, an answer of JSON lines that each carry a piece of base64 audio.
public struct HumeEngine: CloudEngine {
    public static let defaultBaseURL = "https://api.hume.ai"
    public static let streamPath = "/v0/tts/stream/json"
    public static let authHeader = "X-Hume-Api-Key"
    public static let sampleRate = 48000
    /// `DEFAULT_HEADERS`: they name LiveKit's plugin (version 1.9.0 in the clone) as the client.
    public static let upstreamClientHeaders: [(String, String)] = [
        ("X-Hume-Client-Name", "livekit"),
        ("X-Hume-Client-Version", "1.9.0"),
    ]
    /// `DEFAULT_VOICE`.
    public static let defaultVoiceName = "Male English Actor"
    /// `VoiceProvider`.
    public static let libraryProvider = "HUME_AI"
    public static let customProvider = "CUSTOM_VOICE"
    /// Ours: a voice id with this prefix is one of the account's own voices.
    public static let customPrefix = "custom/"

    public var kind: EngineKind { .hume }
    /// Hume's limit for one utterance (not from LiveKit).
    public var maxCharacters: Int { 5000 }

    /// `AudioFormat`: mp3, wav or pcm; upstream's default is mp3.
    public var audioFormat: String
    public var description: String?
    public var speed: Double?
    public var trailingSilence: Double?
    /// `instant_mode`; nil is upstream's default: on when a voice is given.
    public var instantMode: Bool?

    public init(audioFormat: String = "mp3", description: String? = nil, speed: Double? = nil,
                trailingSilence: Double? = nil, instantMode: Bool? = nil) {
        self.audioFormat = audioFormat
        self.description = description
        self.speed = speed
        self.trailingSilence = trailingSilence
        self.instantMode = instantMode
    }

    // MARK: Ours: key check and voices

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        _ = try await transport.checked(try voicesRequest(credentials, provider: Self.libraryProvider, page: 0, size: 1))
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// The library's voices and the account's own, each with every Octave version it works with.
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        var result: [VoiceInfo] = []
        for provider in [Self.libraryProvider, Self.customProvider] {
            var page = 0
            while page < 50 {
                let (data, _) = try await transport.checked(try voicesRequest(credentials, provider: provider, page: page, size: 100))
                guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw EngineError.badResponse("The voice list was not understood.")
                }
                let items = object["voices_page"] as? [[String: Any]] ?? []
                for item in items {
                    guard let id = item["id"] as? String, !id.isEmpty else { continue }
                    let name = item["name"] as? String ?? id
                    let models = (item["compatible_octave_models"] as? [String]).flatMap { $0.isEmpty ? nil : $0 } ?? ["1"]
                    for model in models {
                        result.append(VoiceInfo(engine: .hume, voiceID: provider == Self.customProvider ? Self.customPrefix + id : id,
                                                name: name, languages: [],
                                                detail: (provider == Self.customProvider ? "Your voice · " : "") + "Octave \(model)",
                                                model: model))
                    }
                }
                let total = (object["total_pages"] as? NSNumber)?.intValue ?? 1
                page += 1
                if items.isEmpty || page >= total { break }
            }
        }
        return result
    }

    private func voicesRequest(_ credentials: Credentials, provider: String, page: Int, size: Int) throws -> URLRequest {
        let query = PyURLEncode.urlencode([("provider", .string(provider)), ("page_number", .int(page)), ("page_size", .int(size))])
        guard let url = URL(string: ProviderPort.baseURL(credentials, default: Self.defaultBaseURL) + "/v0/tts/voices?" + query) else {
            throw EngineError.notConfigured
        }
        var request = URLRequest(url: url)
        request.setValue(try ProviderPort.key(credentials), forHTTPHeaderField: Self.authHeader)
        return request
    }

    // MARK: Port

    /// The voice object for a voice: `VoiceById` for a listed voice, `VoiceByName` with upstream's default
    /// voice when none is chosen.
    public static func voiceObject(_ voice: VoiceInfo) -> PyJSON {
        if voice.voiceID.isEmpty {
            return .object([("name", .string(defaultVoiceName)), ("provider", .string(libraryProvider))])
        }
        if voice.voiceID.hasPrefix(customPrefix) {
            return .object([("id", .string(String(voice.voiceID.dropFirst(customPrefix.count)))), ("provider", .string(customProvider))])
        }
        return .object([("id", .string(voice.voiceID)), ("provider", .string(libraryProvider))])
    }

    /// The payload, in the plugin's order. `version` is the voice's Octave model, "1" by default as upstream.
    public static func payload(text: String, voice: PyJSON?, modelVersion: String?, description: String?, speed: Double?,
                               trailingSilence: Double?, instantMode: Bool?, audioFormat: String) -> PyJSON {
        var utterance: [(String, PyJSON)] = [("text", .string(text))]
        if let voice { utterance.append(("voice", voice)) }
        if let description, !description.isEmpty { utterance.append(("description", .string(description))) }
        if let speed, speed != 0 { utterance.append(("speed", .float(speed))) }
        if let trailingSilence, trailingSilence != 0 { utterance.append(("trailing_silence", .float(trailingSilence))) }
        // Default instant_mode is True if a voice is specified, otherwise False
        let instant = instantMode ?? (voice != nil)
        return .object([
            ("utterances", .array([.object(utterance)])),
            ("version", modelVersion.map { .string($0) } ?? .null),
            ("strip_headers", true),
            ("instant_mode", .bool(instant)),
            ("format", .object([("type", .string(audioFormat))])),
        ])
    }

    public func request(_ request: SynthesisRequest, credentials: Credentials) throws -> URLRequest {
        guard let url = URL(string: ProviderPort.baseURL(credentials, default: Self.defaultBaseURL) + Self.streamPath) else {
            throw EngineError.notConfigured
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        // aiohttp.ClientTimeout(total=None, ...): no limit on the whole answer; a long wait still ends the request
        urlRequest.timeoutInterval = 60
        if ProviderPort.sendsUpstreamClientHeaders {
            for (name, value) in Self.upstreamClientHeaders { urlRequest.setValue(value, forHTTPHeaderField: name) }
        }
        urlRequest.setValue(try ProviderPort.key(credentials), forHTTPHeaderField: Self.authHeader)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = Self.payload(text: request.text, voice: Self.voiceObject(request.voice),
                                           modelVersion: request.voice.model.isEmpty ? "1" : request.voice.model,
                                           description: description, speed: speed, trailingSilence: trailingSilence,
                                           instantMode: instantMode, audioFormat: audioFormat).data(.python)
        return urlRequest
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let urlRequest = try self.request(request, credentials: credentials)
        let audio: Data
        do {
            let (data, response) = try await transport.send(urlRequest)
            try ProviderPort.raiseForStatus(data, response)
            audio = try Self.read(data)
        } catch {
            // `except asyncio.TimeoutError` and then `except Exception`: every other failure, a refused key and
            // the service's own error line included, is a connection error
            if ProviderPort.isCancellation(error) { throw CancellationError() }
            if ProviderPort.isTimeout(error) { throw APIError.timeout() }
            throw APIError.connection(cause: error)
        }
        if audio.isEmpty { throw ProviderPort.noAudio(request.text) }
        return ProviderPort.clip(audio: audio, mimeType: "audio/\(audioFormat)", sampleRate: Self.sampleRate, text: request.text)
    }

    /// `async for raw_line in resp.content`: lines end at `\n`; each is stripped of ASCII whitespace, and a
    /// line that is not JSON fails the request.
    public static func read(_ data: Data) throws -> Data {
        var audio = Data()
        for raw in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            var start = raw.startIndex, end = raw.endIndex
            while start < end, isASCIISpace(raw[start]) { start += 1 }
            while end > start, isASCIISpace(raw[end - 1]) { end -= 1 }
            let line = raw[start..<end]
            if line.isEmpty { continue }
            guard let text = String(bytes: line, encoding: .utf8) else { throw APIError("invalid UTF-8 in a line") }
            let event = try ProviderPort.jsonLoads(text)
            if event["type"]?.string == "error" {
                throw APIError(ProviderPort.pyRepr(event))
            }
            if let audioB64 = event["audio"]?.string, !audioB64.isEmpty {
                audio.append(try ProviderPort.b64decode(audioB64))
            }
        }
        return audio
    }

    /// `bytes.strip()` whitespace.
    private static func isASCIISpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte)
    }
}
