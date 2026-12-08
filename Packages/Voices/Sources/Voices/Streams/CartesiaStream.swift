// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-cartesia/livekit/plugins/cartesia/tts.py, constants.py, models.py.
// Telemetry, metrics, log lines and the optional stream pacer are left out.

import Foundation
import Synchronization

/// The Cartesia plugin: the pooled `/tts/websocket` stream (one context per turn, sentences sent with
/// `continue: true`) and the `/tts/bytes` endpoint.
public enum CartesiaLiveKit {
    // MARK: constants.py

    public static let apiAuthHeader = "X-API-Key"
    public static let apiVersionHeader = "Cartesia-Version"
    public static let apiVersion = "2025-04-16"
    public static let apiVersionWithEmbeddingsAndExperimentalControls = "2024-11-13"
    public static let modelIDWithEmbeddingsAndExperimentalControls = "sonic-2-2025-03-07"
    public static let requestIDHeader = "X-Request-Id"
    public static let audioEncoding = "pcm_s16le"
    /// `USER_AGENT`, sent only with `ProviderIdentity.upstream`.
    public static let upstreamUserAgent = "LiveKit Agents Cartesia Plugin/\(ProviderIdentity.upstreamPluginVersion)"

    public static func userAgent(_ identity: ProviderIdentity) -> String {
        identity == .upstream ? upstreamUserAgent : ProviderIdentity.appName
    }

    // MARK: models.py

    public static let defaultVoiceID = "f786b574-daa5-4673-aa0c-cbe3e8534c02"

    /// `_is_sonic_3`.
    public static func isSonic3(_ model: String) -> Bool { model.hasPrefix("sonic-3") }

    // MARK: options

    /// A voice id or an embedding.
    public enum Voice: Sendable, Hashable {
        case id(String)
        case embedding([Double])
    }

    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `_TTSOptions`.
    public struct Options: Sendable {
        public var model: String
        public var encoding: String
        public var sampleRate: Int
        public var voice: Voice
        /// A number, or a name such as "fast"; kept as the value Python holds so it encodes the same.
        public var speed: PyJSON?
        public var emotion: [String]?
        public var volume: Double?
        public var wordTimestamps: Bool
        public var addPhonemeTimestamps: Bool
        public var useNormalizedTimestamps: Bool
        public var apiKey: String
        public var language: LiveKitLanguageCode?
        public var baseURL: String
        public var apiVersion: String
        public var pronunciationDictID: String?

        /// `TTS.__init__`'s defaults; a speed, emotion, volume or dictionary is checked as upstream checks it.
        public init(apiKey: String, model: String = "sonic-3", language: String? = "en", encoding: String = "pcm_s16le",
                    voice: Voice = .id(defaultVoiceID), speed: PyJSON? = nil, emotion: [String]? = nil, volume: Double? = nil,
                    sampleRate: Int = 24000, wordTimestamps: Bool = true, addPhonemeTimestamps: Bool = false,
                    useNormalizedTimestamps: Bool = false, pronunciationDictID: String? = nil,
                    baseURL: String = "https://api.cartesia.ai", apiVersion: String = CartesiaLiveKit.apiVersion) throws(InvalidOption) {
            self.model = model
            self.language = language.flatMap { $0.isEmpty ? nil : LiveKitLanguageCode($0) }
            self.encoding = encoding
            self.sampleRate = sampleRate
            self.voice = voice
            self.speed = speed
            self.emotion = emotion
            self.volume = volume
            self.apiKey = apiKey
            self.baseURL = baseURL
            self.wordTimestamps = wordTimestamps
            self.addPhonemeTimestamps = addPhonemeTimestamps
            self.useNormalizedTimestamps = useNormalizedTimestamps
            self.apiVersion = apiVersion
            self.pronunciationDictID = pronunciationDictID
            if speed?.isTrue == true || emotion?.isEmpty == false || (volume ?? 0) != 0 || pronunciationDictID?.isEmpty == false {
                try checkGenerationConfig()
            }
        }

        /// `_check_generation_config`: only the error is ported; the warnings are logs upstream.
        public func checkGenerationConfig() throws(InvalidOption) {
            if isSonic3(model), let speed, speed.isTrue {
                // an int such as 1 is a valid speed too; bool is an int subclass, so it is excluded
                switch speed {
                case .int, .float: break
                default: throw InvalidOption(description: "speed must be a number for sonic-3")
                }
            }
        }

        public func httpURL(_ path: String) -> String { "\(baseURL)\(path)" }

        /// `get_ws_url`: the first "http" becomes "ws".
        public func wsURL(_ path: String) -> String {
            guard let range = baseURL.range(of: "http") else { return "\(baseURL)\(path)" }
            return baseURL.replacingCharacters(in: range, with: "ws") + path
        }

        public var capabilities: StreamCapabilities { StreamCapabilities(streaming: true, alignedTranscript: wordTimestamps) }
    }

    /// `_to_cartesia_options`.
    public static func cartesiaOptions(_ opts: Options, streaming: Bool) -> PyJSON {
        var voice: [(String, PyJSON)]
        switch opts.voice {
        case .id(let id): voice = [("mode", "id"), ("id", .string(id))]
        case .embedding(let values): voice = [("mode", "embedding"), ("embedding", .array(values.map { .float($0) }))]
        }
        if opts.apiVersion == apiVersionWithEmbeddingsAndExperimentalControls {
            var controls: [(String, PyJSON)] = []
            if let speed = opts.speed, speed.isTrue { controls.append(("speed", speed)) }
            if let emotion = opts.emotion, !emotion.isEmpty { controls.append(("emotion", .array(emotion.map { .string($0) }))) }
            if !controls.isEmpty { voice.append(("__experimental_controls", .object(controls))) }
        }
        var options: [(String, PyJSON)] = [
            ("model_id", .string(opts.model)),
            ("voice", .object(voice)),
            ("output_format", .object([("container", "raw"), ("encoding", .string(opts.encoding)), ("sample_rate", .int(opts.sampleRate))])),
            ("language", opts.language.map { .string($0.language) } ?? .null),
        ]
        if let dict = opts.pronunciationDictID, !dict.isEmpty { options.append(("pronunciation_dict_id", .string(dict))) }
        // a plain string comparison of the dates, as upstream does
        if opts.apiVersion > apiVersionWithEmbeddingsAndExperimentalControls && isSonic3(opts.model) {
            var config: [(String, PyJSON)] = []
            if let speed = opts.speed, speed.isTrue { config.append(("speed", speed)) }
            if let first = opts.emotion?.first { config.append(("emotion", .string(first))) }
            if let volume = opts.volume, volume != 0 { config.append(("volume", .float(volume))) }
            if !config.isEmpty { options.append(("generation_config", .object(config))) }
        }
        if streaming {
            options.append(("add_timestamps", .bool(opts.wordTimestamps)))
            if opts.addPhonemeTimestamps { options.append(("add_phoneme_timestamps", true)) }
            if opts.useNormalizedTimestamps { options.append(("use_normalized_timestamps", true)) }
        }
        return .object(options)
    }

    /// The `/tts/bytes` request `ChunkedStream._run` sends.
    public static func bytesRequest(_ opts: Options, text: String, identity: ProviderIdentity = ProviderIdentity.current) throws -> URLRequest {
        guard let url = URL(string: opts.httpURL("/tts/bytes")) else { throw APIError.connection("Invalid URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(opts.apiKey, forHTTPHeaderField: apiAuthHeader)
        request.setValue(opts.apiVersion, forHTTPHeaderField: apiVersionHeader)
        request.setValue(userAgent(identity), forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = cartesiaOptions(opts, streaming: false).settingKey("transcript", .string(text)).data(.python)
        request.timeoutInterval = 30
        return request
    }

    /// The handshake `_connect_ws` sends.
    public static func socketRequest(_ opts: Options, identity: ProviderIdentity = ProviderIdentity.current) throws -> URLRequest {
        guard let url = URL(string: opts.wsURL("/tts/websocket?cartesia_version=\(opts.apiVersion)")) else {
            throw APIError.connection("Invalid URL.")
        }
        var request = URLRequest(url: url)
        request.setValue(userAgent(identity), forHTTPHeaderField: "User-Agent")
        request.setValue(opts.apiKey, forHTTPHeaderField: apiAuthHeader)
        return request
    }

    /// `_connect_ws`: errors carry no cause, since a handshake error or a transport error can hold the key.
    public static func connectWS(_ opts: Options, transport: any WebSocketTransport, timeout: Double,
                                 identity: ProviderIdentity = ProviderIdentity.current) async throws -> any WebSocketConnection {
        let request = try socketRequest(opts, identity: identity)
        do {
            return try await withStreamTimeout(timeout) { try await transport.connect(request) }
        } catch is StreamTimeout {
            throw APIError.timeout()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError {
            switch error.kind {
            case .status(let code, _):
                // authentication headers can appear in the request info
                throw APIError.status(APIError.httpReasonPhrases[code] ?? "", statusCode: code)
            case .timeout:
                throw APIError.timeout()
            default:
                // transport errors can contain credentials in URLs
                throw APIError.connection(typeName(error.cause ?? error))
            }
        } catch {
            throw APIError.connection(typeName(error))
        }
    }

    static func typeName(_ error: any Error) -> String { String(describing: type(of: error)) }

    // MARK: TTS

    /// The pooled sockets of one key: `ConnectionPool(max_session_duration=300, mark_refreshed_on_get=True)`.
    public final class Sockets: Sendable {
        private let settings: Locked<Options>
        public let pool: SocketPool

        public init(_ opts: Options, transport: any WebSocketTransport, identity: ProviderIdentity = ProviderIdentity.current) {
            let settings = Locked(opts)
            self.settings = settings
            pool = SocketPool(maxSessionDuration: 300, markRefreshedOnGet: true) { timeout in
                try await connectWS(settings.value, transport: transport, timeout: timeout, identity: identity)
            }
        }

        var apiVersion: String { settings.withLock { $0.apiVersion } }

        /// A new API version rides on the socket address, so pooled sockets go stale.
        public func setAPIVersion(_ version: String) async -> Bool {
            let changed = settings.withLock { s -> Bool in
                guard s.apiVersion != version else { return false }
                s.apiVersion = version
                return true
            }
            if changed { await pool.invalidate() }
            return changed
        }
    }

    /// `TTS`: the options and the pooled sockets.
    public actor Client {
        public private(set) var opts: Options
        public let sockets: Sockets
        private let http: any HTTPStreamTransport
        private let identity: ProviderIdentity
        /// `self._sentence_tokenizer`: blingfire's `SentenceTokenizer()` upstream.
        public let sentenceTokenizer: BlingfireSentenceTokenizer

        public init(_ opts: Options, sockets: Sockets, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                    tokenizer: BlingfireSentenceTokenizer = BlingfireSentenceTokenizer(),
                    identity: ProviderIdentity = ProviderIdentity.current) {
            self.opts = opts
            self.sockets = sockets
            self.http = http
            self.identity = identity
            self.sentenceTokenizer = tokenizer
        }

        public var model: String { opts.model }
        public var provider: String { "Cartesia" }

        public func prewarm() async { await sockets.pool.prewarm() }

        /// `update_options`: only the API version needs new sockets; the rest rides in each request.
        @discardableResult
        public func updateOptions(model: String? = nil, language: String?? = nil, voice: Voice? = nil, speed: PyJSON? = nil,
                                  emotion: [String]? = nil, volume: Double? = nil, pronunciationDictID: String? = nil,
                                  addPhonemeTimestamps: Bool? = nil, useNormalizedTimestamps: Bool? = nil,
                                  apiVersion: String? = nil) async throws(InvalidOption) -> Bool {
            if let model { opts.model = model }
            if let language { opts.language = language.flatMap { $0.isEmpty ? nil : LiveKitLanguageCode($0) } }
            if let voice { opts.voice = voice }
            if let speed { opts.speed = speed }
            if let emotion { opts.emotion = emotion }
            if let volume { opts.volume = volume }
            if let pronunciationDictID { opts.pronunciationDictID = pronunciationDictID }
            if let addPhonemeTimestamps { opts.addPhonemeTimestamps = addPhonemeTimestamps }
            if let useNormalizedTimestamps { opts.useNormalizedTimestamps = useNormalizedTimestamps }
            var invalidated = false
            if let apiVersion, apiVersion != opts.apiVersion {
                opts.apiVersion = apiVersion
                invalidated = await sockets.setAPIVersion(apiVersion)
            }
            if speed?.isTrue == true || emotion?.isEmpty == false || (volume ?? 0) != 0 || pronunciationDictID?.isEmpty == false {
                try opts.checkGenerationConfig()
            }
            return invalidated
        }

        // MARK: ChunkedStream._run

        public func runChunked(_ text: String, output: SegmentOutput, options: APIConnectOptions) async throws {
            let request = try bytesRequest(opts, text: text, identity: identity)
            do {
                let (pieces, response) = try await http.stream(request)
                guard (200..<300).contains(response.statusCode) else { throw APIError.raisedForStatus(response) }
                for try await piece in pieces { output.push(piece) }
                output.flush()
            } catch let error as APIError where error.statusCode != nil {
                throw APIError.status(error.message, statusCode: error.statusCode!)
            } catch let error as URLError where error.code == .timedOut {
                throw APIError.timeout()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw APIError.connection(cause: error)
            }
        }

        // MARK: SynthesizeStream._run

        /// One turn on a pooled socket. `input` is what was pushed; the input is ended after it.
        public func runStream(input: [StreamInput], output: SegmentOutput, options: APIConnectOptions) async throws {
            let opts = self.opts
            let requestID = LiveKitTokenizer.shortUUID()
            let tokenizer = sentenceTokenizer
            // the tokenizer is a sentence tokenizer, so each sentence is sent without waiting
            let flushOnChunk = true
            let inputSent = Waiter()
            let sentTokens = Mutex<[String]>([])
            let inputClosed = Mutex(false)
            let contextID = LiveKitTokenizer.shortUUID()

            @Sendable func send(_ ws: any WebSocketConnection) async throws {
                var stream = tokenizer.stream()
                var base = cartesiaOptions(opts, streaming: true)
                if flushOnChunk { base = base.settingKey("max_buffer_delay_ms", 0) }
                func sendTokens(_ tokens: [TokenData]) async throws {
                    for ev in tokens {
                        var pkt = base.settingKey("context_id", .string(contextID))
                        pkt = pkt.settingKey("transcript", .string(ev.token + " "))
                        sentTokens.withLock { $0.append(ev.token + " ") }
                        pkt = pkt.settingKey("continue", true)
                        try await ws.send(text: pkt.encoded(.python))
                        inputSent.succeed()
                    }
                }
                for item in input {
                    switch item {
                    case .text(let text): try await sendTokens(try stream.push(text))
                    case .flush: try await sendTokens(try stream.flush())
                    }
                }
                let rest = try stream.endInput()
                inputClosed.withLock { $0 = true }
                try await sendTokens(rest)
                var end = base.settingKey("context_id", .string(contextID))
                end = end.settingKey("transcript", " ")
                sentTokens.withLock { $0.append(" ") }
                end = end.settingKey("continue", false)
                try await ws.send(text: end.encoded(.python))
                inputSent.succeed()
            }

            @Sendable func receive(_ ws: any WebSocketConnection) async throws {
                var currentSegmentID: PyJSON?
                try await inputSent.wait()
                var skipAligning = false
                while true {
                    let msg: WebSocketMessage
                    do {
                        msg = try await ws.receive(timeout: options.timeout)
                    } catch let closed as WebSocketClosed {
                        throw APIError.status("Cartesia connection closed unexpectedly", statusCode: closed.code,
                                              requestID: requestID, body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                    }
                    guard case .text(let text) = msg else { continue }
                    let data = try PyJSON.parse(Data(text.utf8))
                    let segmentID = data["context_id"]
                    // a pooled socket may still hold audio or done of an interrupted context: skip other ids
                    if let segmentID, segmentID != .null, segmentID.string != contextID { continue }
                    if currentSegmentID == nil {
                        currentSegmentID = segmentID ?? .null
                        output.startSegment(segmentID: segmentID?.string ?? "")
                    }
                    if let audio = data.getTruthy("data")?.string {
                        output.push(Data(base64Encoded: audio) ?? Data())
                    } else if data.getTruthy("done") != nil {
                        if inputClosed.withLock({ $0 }) {
                            // close only if the input stream is closed
                            output.endInput()
                            break
                        }
                    } else if let stamps = data.getTruthy("word_timestamps") {
                        // assuming Cartesia echoes the sent text in the original format and order
                        let words = stamps["words"]?.arrayValue ?? []
                        let starts = stamps["start"]?.arrayValue ?? []
                        let ends = stamps["end"]?.arrayValue ?? []
                        for (wordValue, (start, end)) in zip(words, zip(starts, ends)) {
                            var word = wordValue.string ?? wordValue.pythonRepr
                            sentTokens.withLock { tokens in
                                if tokens.isEmpty || skipAligning {
                                    word = "\(word) "
                                    skipAligning = true
                                } else {
                                    var sent = PyString.scalars(tokens.removeFirst())
                                    let w = PyString.scalars(word)
                                    let idx = PyString.find(sent, w)
                                    if idx != -1 {
                                        word = PyString.string(PyString.slice(sent, 0, idx + w.count))
                                        sent = PyString.slice(sent, idx + w.count)
                                        if !PyString.strip(sent).isEmpty {
                                            tokens.insert(PyString.string(sent), at: 0)
                                        } else if !sent.isEmpty && !tokens.isEmpty {
                                            // merge the remaining whitespace into the next sentence
                                            tokens[0] = PyString.string(sent) + tokens[0]
                                        }
                                    } else {
                                        word = "\(word) "
                                        skipAligning = true
                                    }
                                }
                            }
                            output.pushTimedTranscript(TimedString(text: word, startTime: start.double, endTime: end.double))
                        }
                    } else if data.getTruthy("phoneme_timestamps") != nil {
                        // received but not surfaced by the output emitter
                    } else if data["type"]?.string == "error" {
                        throw APIError("Cartesia returned error: \(data.pythonRepr)")
                    } else if data["type"]?.string == "flush_done" {
                        // nothing to do
                    }
                    // anything else is logged as unexpected upstream
                }
            }

            do {
                try await sockets.pool.withConnection(timeout: options.timeout) { ws in
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await send(ws) }
                        group.addTask { try await receive(ws) }
                        defer { inputSent.succeed() }
                        try await group.waitForAll()
                    }
                }
            } catch is StreamTimeout {
                throw APIError.timeout()
            } catch let error as APIError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw APIError.connection(cause: error)
            }
        }
    }

    /// What was pushed into a stream.
    public typealias StreamInput = ElevenLabsLiveKit.StreamInput
}

// MARK: Our engine

/// Cartesia as a streaming engine: each sentence is one context on a pooled socket, with word times. Our
/// layer over the exact port: the options for a book are picked in `options(for:)`.
public struct CartesiaStreamingEngine: StreamingEngine {
    public let clients: StreamClients
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    public var maxInFlight = 2

    public init(clients: StreamClients = .shared, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep) {
        self.clients = clients
        self.http = http
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
    }

    public var kind: EngineKind { .cartesia }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: true)
    }

    /// The options for a book: the voice's model (the HTTP engine's default when it has none), the book's
    /// language, and the API version the HTTP engine uses, since Cartesia no longer takes upstream's.
    public static func options(for voice: VoiceInfo, language: String, credentials: Credentials) throws -> CartesiaLiveKit.Options {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        let model = voice.model.isEmpty ? CartesiaEngine.defaultModel : voice.model
        return try CartesiaLiveKit.Options(apiKey: key, model: model, language: language.isEmpty ? nil : language,
                                           voice: .id(voice.voiceID), sampleRate: CartesiaEngine.sampleRate,
                                           apiVersion: CartesiaEngine.apiVersion)
    }

    static func socketsKey(_ opts: CartesiaLiveKit.Options) -> String {
        ["cartesia", StreamClients.fingerprint(opts.apiKey), opts.baseURL, opts.apiVersion].joined(separator: "|")
    }

    func sockets(_ opts: CartesiaLiveKit.Options, ws: any WebSocketTransport) -> CartesiaLiveKit.Sockets {
        clients.client(Self.socketsKey(opts), transport: ws) { CartesiaLiveKit.Sockets(opts, transport: ws) }
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let opts = try Self.options(for: voice, language: language, credentials: credentials)
        let client = CartesiaLiveKit.Client(opts, sockets: sockets(opts, ws: ws), http: self.http)
        let encoding = AudioEncoding.pcm16(sampleRate: opts.sampleRate, channels: 1)
        return StreamedSegmentSession(
            options: options, maxInFlight: maxInFlight, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: encoding, progress: progress, emit: emit)
            },
            run: { segment, _, output in
                try await client.runStream(input: [.text(segment.text), .flush], output: output, options: options)
            })
    }

    /// Closes the sockets kept for Cartesia, as when the key is removed or changed.
    public func forget() async {
        for case let sockets as CartesiaLiveKit.Sockets in clients.remove(prefix: "cartesia|") { await sockets.pool.close() }
    }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let opts = try? CartesiaLiveKit.Options(apiKey: key, apiVersion: CartesiaEngine.apiVersion) else { return }
        await sockets(opts, ws: ws).pool.prewarm()
    }
}
