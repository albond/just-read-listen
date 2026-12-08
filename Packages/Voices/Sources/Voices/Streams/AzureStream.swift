// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-azure/livekit/plugins/azure/tts.py.

import Foundation

/// The Azure plugin: one SSML request to the REST endpoint, the raw samples read as they arrive.
public enum AzureLiveKit {
    /// `SUPPORTED_OUTPUT_FORMATS`.
    public static let supportedOutputFormats: [Int: String] = [
        8000: "raw-8khz-16bit-mono-pcm",
        16000: "raw-16khz-16bit-mono-pcm",
        22050: "raw-22050hz-16bit-mono-pcm",
        24000: "raw-24khz-16bit-mono-pcm",
        44100: "raw-44100hz-16bit-mono-pcm",
        48000: "raw-48khz-16bit-mono-pcm",
    ]
    public static let supportedSampleRates = [8000, 16000, 22050, 24000, 44100, 48000]
    public static let defaultVoice = "en-US-JennyNeural"
    /// The `User-Agent` upstream sends, only with `ProviderIdentity.upstream`.
    public static let upstreamUserAgent = "LiveKit Agents"

    public static func userAgent(_ identity: ProviderIdentity) -> String {
        identity == .upstream ? upstreamUserAgent : ProviderIdentity.appName
    }

    /// Python's `ValueError`.
    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// A prosody value: a name such as "slow", or a number.
    public enum ProsodyValue: Sendable, Hashable, CustomStringConvertible {
        case named(String)
        case number(Double)

        /// `str(value)` as the f-string writes it.
        public var description: String {
            switch self {
            case .named(let s): s
            case .number(let d): PyString.repr(d)
            }
        }
    }

    /// `ProsodyConfig`, checked as `validate()` checks it.
    public struct ProsodyConfig: Sendable, Hashable {
        public var rate: ProsodyValue?
        public var volume: ProsodyValue?
        public var pitch: String?

        public init(rate: ProsodyValue? = nil, volume: ProsodyValue? = nil, pitch: String? = nil) throws(InvalidOption) {
            self.rate = rate
            self.volume = volume
            self.pitch = pitch
            try validate()
        }

        public func validate() throws(InvalidOption) {
            // `if self.rate:` is false for 0.0, so a zero is not checked
            switch rate {
            case .number(let r)? where r != 0 && !(0.5 <= r && r <= 2):
                throw InvalidOption(description: "Prosody rate must be between 0.5 and 2")
            case .named(let r)? where !r.isEmpty && !["x-slow", "slow", "medium", "fast", "x-fast"].contains(r):
                throw InvalidOption(description: "Prosody rate must be one of 'x-slow', 'slow', 'medium', 'fast', 'x-fast'")
            default: break
            }
            switch volume {
            case .number(let v)? where v != 0 && !(0 <= v && v <= 100):
                throw InvalidOption(description: "Prosody volume must be between 0 and 100")
            case .named(let v)? where !v.isEmpty && !["silent", "x-soft", "soft", "medium", "loud", "x-loud"].contains(v):
                throw InvalidOption(description: "Prosody volume must be one of 'silent', 'x-soft', 'soft', 'medium', 'loud', 'x-loud'")
            default: break
            }
            if let pitch, !pitch.isEmpty, !["x-low", "low", "medium", "high", "x-high"].contains(pitch) {
                throw InvalidOption(description: "Prosody pitch must be one of 'x-low', 'low', 'medium', 'high', 'x-high'")
            }
        }
    }

    /// `StyleConfig`.
    public struct StyleConfig: Sendable, Hashable {
        public var style: String
        public var degree: Double?

        public init(style: String, degree: Double? = nil) throws(InvalidOption) {
            self.style = style
            self.degree = degree
            if let degree, !(0.1 <= degree && degree <= 2.0) { throw InvalidOption(description: "Style degree must be between 0.1 and 2.0") }
        }
    }

    /// `_TTSOptions`, filled and checked as `TTS.__init__` does (the environment variables are not read).
    public struct Options: Sendable, Hashable {
        public var sampleRate: Int
        public var subscriptionKey: String?
        public var region: String?
        public var voice: String
        public var language: LiveKitLanguageCode?
        public var speechEndpoint: String?
        public var deploymentID: String?
        public var prosody: ProsodyConfig?
        public var style: StyleConfig?
        public var lexiconURI: String?
        public var authToken: String?

        public init(voice: String = defaultVoice, language: String? = nil, sampleRate: Int = 24000, prosody: ProsodyConfig? = nil,
                    style: StyleConfig? = nil, lexiconURI: String? = nil, speechKey: String? = nil, speechRegion: String? = nil,
                    speechEndpoint: String? = nil, deploymentID: String? = nil, speechAuthToken: String? = nil) throws(InvalidOption) {
            guard supportedOutputFormats[sampleRate] != nil else {
                throw InvalidOption(description: "Unsupported sample rate \(sampleRate). Supported: \(supportedSampleRates)")
            }
            let hasEndpoint = !(speechEndpoint ?? "").isEmpty
            let hasKeyAndRegion = !(speechKey ?? "").isEmpty && !(speechRegion ?? "").isEmpty
            let hasTokenAndRegion = !(speechAuthToken ?? "").isEmpty && !(speechRegion ?? "").isEmpty
            if !(hasEndpoint || hasKeyAndRegion || hasTokenAndRegion) {
                throw InvalidOption(description: "Authentication requires one of: speech_endpoint (AZURE_SPEECH_ENDPOINT), "
                    + "speech_key & speech_region (AZURE_SPEECH_KEY & AZURE_SPEECH_REGION), or speech_auth_token & speech_region.")
            }
            try prosody?.validate()
            self.sampleRate = sampleRate
            self.subscriptionKey = speechKey
            self.region = speechRegion
            self.speechEndpoint = speechEndpoint
            self.voice = voice
            self.deploymentID = deploymentID
            self.language = language.flatMap { $0.isEmpty ? nil : LiveKitLanguageCode($0) }
            self.prosody = prosody
            self.style = style
            self.lexiconURI = lexiconURI
            self.authToken = speechAuthToken
        }

        /// `get_endpoint_url`.
        public var endpointURL: String {
            let base = (speechEndpoint?.isEmpty == false ? speechEndpoint : nil)
                ?? "https://\(region ?? "None").tts.speech.microsoft.com/cognitiveservices/v1"
            if let deploymentID, !deploymentID.isEmpty { return "\(base)?deploymentId=\(deploymentID)" }
            return base
        }

        /// The `model` property: where the voice runs, the voice, and the deployment.
        public var model: String {
            let location: String
            if let endpoint = speechEndpoint, !endpoint.isEmpty {
                let trimmed = PyString.strip(endpoint)
                location = Self.hostname(trimmed.contains("://") ? trimmed : "//\(trimmed)") ?? trimmed
            } else if let region, !region.isEmpty {
                location = region
            } else {
                return "unknown"
            }
            var model = "\(location):\(voice)"
            if let deploymentID, !deploymentID.isEmpty { model += ":\(deploymentID)" }
            return model
        }

        /// `urlparse(url).hostname`: the host, lowercased, without user info or port.
        static func hostname(_ url: String) -> String? {
            guard let start = url.range(of: "//") else { return nil }
            var netloc = url[start.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let at = netloc.lastIndex(of: "@") { netloc = netloc[netloc.index(after: at)...] }
            if let colon = netloc.lastIndex(of: ":"), !netloc.hasPrefix("[") { netloc = netloc[..<colon] }
            let host = netloc.lowercased()
            return host.isEmpty ? nil : host
        }
    }

    /// `ChunkedStream._build_ssml`. The text goes in as it is, as upstream puts it; escaping it is the caller's.
    public static func buildSSML(_ opts: Options, text: String) -> String {
        let lang = opts.language?.code ?? "en-US"
        var ssml = "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" "
            + "xmlns:mstts=\"http://www.w3.org/2001/mstts\" xml:lang=\"\(lang)\">"
        ssml += "<voice name=\"\(opts.voice)\">"
        if let lexicon = opts.lexiconURI { ssml += "<lexicon uri=\"\(lexicon)\"/>" }
        if let style = opts.style {
            let degree = style.degree.flatMap { $0 != 0 ? " styledegree=\"\(PyString.repr($0))\"" : nil } ?? ""
            ssml += "<mstts:express-as style=\"\(style.style)\"\(degree)>"
        }
        if let p = opts.prosody {
            let rate = p.rate.map { " rate=\"\($0)\"" } ?? ""
            let volume = p.volume.map { " volume=\"\($0)\"" } ?? ""
            let pitch = p.pitch.map { " pitch=\"\($0)\"" } ?? ""
            ssml += "<prosody\(rate)\(volume)\(pitch)>\(text)</prosody>"
        } else {
            ssml += text
        }
        if opts.style != nil { ssml += "</mstts:express-as>" }
        ssml += "</voice></speak>"
        return ssml
    }

    /// The request `ChunkedStream._run` sends: a bearer token wins over the key.
    public static func request(_ opts: Options, text: String, identity: ProviderIdentity = ProviderIdentity.current) throws -> URLRequest {
        guard let url = URL(string: opts.endpointURL) else { throw APIError.connection("Invalid URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        request.setValue(supportedOutputFormats[opts.sampleRate], forHTTPHeaderField: "X-Microsoft-OutputFormat")
        request.setValue(userAgent(identity), forHTTPHeaderField: "User-Agent")
        if let token = opts.authToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else if let key = opts.subscriptionKey, !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        }
        // aiohttp's `data=str` sends the text as UTF-8
        request.httpBody = Data(buildSSML(opts, text: text).utf8)
        request.timeoutInterval = 30
        return request
    }

    /// `ChunkedStream._run`: raw samples pushed as they arrive.
    public static func run(_ opts: Options, text: String, http: any HTTPStreamTransport, output: SegmentOutput,
                           identity: ProviderIdentity = ProviderIdentity.current) async throws {
        let request = try request(opts, text: text, identity: identity)
        do {
            let (pieces, response) = try await http.stream(request)
            guard (200..<300).contains(response.statusCode) else { throw APIError.raisedForStatus(response) }
            for try await piece in pieces { output.push(piece) }
        } catch let error as APIError where error.statusCode != nil {
            var status = APIError.status(error.message, statusCode: error.statusCode!)
            status.retryAfter = error.retryAfter
            throw status
        } catch let error as URLError where error.code == .timedOut {
            throw APIError.timeout()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(error.localizedDescription, cause: error)
        }
    }
}

// MARK: Our engine

/// Azure as a streaming engine: each sentence is one SSML request whose raw samples are handed on as they come,
/// so playback starts before the sentence is made. Our layer: the text is escaped for SSML and the app's pitch
/// steps are given as Azure's pitch names, before the exact port builds the request.
public struct AzureStreamingEngine: StreamingEngine {
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep

    public init(http: any HTTPStreamTransport = URLSessionStreamTransport(), lookup: SegmentSession.Lookup? = nil,
                store: SegmentSession.Store? = nil, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep) {
        self.http = http
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
    }

    public var kind: EngineKind { .azure }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    /// Pitch steps from -5 to 5 as Azure's names; HD voices take no pitch.
    public static func pitchName(_ pitch: Int, voice: VoiceInfo) -> String? {
        guard pitch != 0, !AzureEngine.isHD(voice) else { return nil }
        switch max(-5, min(5, pitch)) {
        case ...(-3): return "x-low"
        case -2 ... -1: return "low"
        case 1...2: return "high"
        default: return "x-high"
        }
    }

    public static func options(for request: SynthesisRequest, credentials: Credentials) throws -> AzureLiveKit.Options {
        let (key, region) = try AzureEngine.account(credentials)
        let language = request.language.isEmpty ? (request.voice.languages.first ?? "en-US") : request.language
        let prosody = try pitchName(request.pitch, voice: request.voice).map { name throws in try AzureLiveKit.ProsodyConfig(pitch: name) }
        return try AzureLiveKit.Options(voice: request.voice.voiceID, language: language, sampleRate: 24000, prosody: prosody,
                                        speechKey: key, speechRegion: region)
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        _ = try AzureEngine.account(credentials)
        let stream = self.http
        return StreamedSegmentSession(
            options: options, maxInFlight: 2, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: .pcm16(sampleRate: 24000, channels: 1), progress: progress, emit: emit)
            },
            run: { segment, _, output in
                let opts = try Self.options(for: segment.request, credentials: credentials)
                output.startSegment(segmentID: segment.id)
                try await AzureLiveKit.run(opts, text: AzureEngine.escape(segment.text), http: stream, output: output)
            })
    }
}
