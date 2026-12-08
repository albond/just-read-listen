// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-deepgram/livekit/plugins/deepgram/tts.py, tts_v2.py, _utils.py,
// models.py. Telemetry, metrics and log lines are left out.

import Foundation

/// The Deepgram plugin: Aura over `/v1/speak` and Flux over `/v2/speak`, each as a pooled WebSocket (one word
/// stream per turn, `Speak` per word then `Flush`) and as a plain HTTP request.
public enum DeepgramLiveKit {
    /// `TTS` (Aura, `/v1/speak`) or `TTSv2` (Flux, `/v2/speak`).
    public enum Version: Sendable, Hashable {
        case v1
        case v2
    }

    public static let baseURL = "https://api.deepgram.com/v1/speak"
    public static let baseURLV2 = "https://api.deepgram.com/v2/speak"
    public static let numChannels = 1
    public static let minSpeed = 0.7
    public static let maxSpeed = 1.5
    public static let minSpeedV2 = 0.5
    public static let maxSpeedV2 = 1.5
    public static let speedStep = 0.05
    public static let defaultModel = "aura-2-andromeda-en"
    public static let defaultModelV2 = "flux-alexis-en"
    /// `SynthesizeStream._FLUSH_MSG` and `_CLOSE_MSG`.
    public static let flushMessage = PyJSON.object([("type", "Flush")]).encoded()
    public static let closeMessage = PyJSON.object([("type", "Close")]).encoded()

    /// Python's `ValueError`.
    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `tts_v2._ENCODING_TO_MIMETYPE`.
    public static let encodingToMimeType: [(String, String)] = [
        ("linear16", "audio/pcm"), ("mp3", "audio/mp3"), ("opus", "audio/opus"), ("flac", "audio/flac"), ("aac", "audio/aac"),
    ]

    /// `tts_v2._encoding_to_mimetype`.
    public static func mimeType(_ encoding: String) throws(InvalidOption) -> String {
        guard let found = encodingToMimeType.first(where: { $0.0 == encoding }) else {
            throw InvalidOption(description: "unsupported Deepgram Flux TTS encoding \(PyString.repr(encoding)); "
                + "supported encodings are: \(encodingToMimeType.map(\.0).joined(separator: ", "))")
        }
        return found.1
    }

    /// `tts_v2._validated_speed`: in range, on the 0.05 grid, and sent as the exact step.
    public static func validatedSpeedV2(_ speed: Double) throws(InvalidOption) -> Double {
        // a little slack at the ends for float noise; also rejects nan and infinities
        if !(minSpeedV2 - 1e-6 <= speed && speed <= maxSpeedV2 + 1e-6) {
            throw InvalidOption(description: "speed must be between \(PyString.repr(minSpeedV2)) and \(PyString.repr(maxSpeedV2)), but got \(PyString.repr(speed))")
        }
        let steps = speed / speedStep
        if abs(steps - steps.rounded(.toNearestOrEven)) > 1e-6 {
            throw InvalidOption(description: "speed must be a multiple of \(PyString.repr(speedStep)), but got \(PyString.repr(speed))")
        }
        // Python's round(x, 2): the grid values are never on a half, so rounding the scaled value matches it
        return ((steps.rounded(.toNearestOrEven) * speedStep) * 100).rounded(.toNearestOrEven) / 100
    }

    /// The v1 check in `TTS.__init__` and `update_options`.
    public static func checkSpeedV1(_ speed: Double) throws(InvalidOption) {
        if !(minSpeed <= speed && speed <= maxSpeed) {
            throw InvalidOption(description: "speed must be between \(PyString.repr(minSpeed)) and \(PyString.repr(maxSpeed)), but got \(PyString.repr(speed))")
        }
    }

    /// `_TTSOptions` and `_TTSOptionsV2`.
    public struct Options: Sendable {
        public var version: Version
        public var model: String
        public var encoding: String
        public var sampleRate: Int
        public var wordTokenizer: BasicWordTokenizer
        public var baseURL: String
        public var apiKey: String
        public var mipOptOut: Bool
        public var bitRate: Int?
        public var speed: Double?

        public init(version: Version = .v1, apiKey: String, model: String? = nil, encoding: String = "linear16",
                    sampleRate: Int = 24000, bitRate: Int? = nil, speed: Double? = nil, baseURL: String? = nil,
                    wordTokenizer: BasicWordTokenizer? = nil, mipOptOut: Bool = false) throws(InvalidOption) {
            var speed = speed
            if let s = speed {
                switch version {
                case .v1: try checkSpeedV1(s)
                case .v2: speed = try validatedSpeedV2(s)
                }
            }
            self.version = version
            self.model = model ?? (version == .v1 ? defaultModel : defaultModelV2)
            self.encoding = encoding
            self.sampleRate = sampleRate
            self.bitRate = bitRate
            self.speed = speed
            self.wordTokenizer = wordTokenizer ?? BasicWordTokenizer(ignorePunctuation: false)
            self.baseURL = baseURL ?? (version == .v1 ? DeepgramLiveKit.baseURL : baseURLV2)
            self.apiKey = apiKey
            self.mipOptOut = mipOptOut
        }

        /// `TTSCapabilities(streaming=True)`: no aligned transcript.
        public var capabilities: StreamCapabilities { StreamCapabilities(streaming: true, alignedTranscript: false) }
    }

    /// A query value as the plugins build the dict: bools are lowered to "true"/"false" by `_to_deepgram_url`.
    public enum Value: Sendable, Hashable {
        case string(String)
        case int(Int)
        case float(Double)
        case bool(Bool)

        var encoded: PyURLEncode.Value {
            switch self {
            case .string(let s): .string(s)
            case .int(let i): .int(i)
            case .float(let d): .float(d)
            // lowercase bools
            case .bool(let b): .string(b ? "true" : "false")
            }
        }
    }

    /// `_to_deepgram_url(opts, base_url, websocket=)`: `urlencode(opts, doseq=True)` after the scheme is turned.
    public static func deepgramURL(_ opts: [(String, Value)], baseURL: String, websocket: Bool) -> String {
        var base = baseURL
        if websocket && base.hasPrefix("http") {
            base = "ws" + base.dropFirst(4)
        } else if !websocket && base.hasPrefix("ws") {
            base = "http" + base.dropFirst(2)
        }
        return "\(base)?\(PyURLEncode.urlencode(opts.map { ($0.0, $0.1.encoded) }))"
    }

    /// The `config` dict `_connect_ws` builds. Flux streams linear16 only, so it never sends `bit_rate`.
    public static func socketConfig(_ opts: Options) -> [(String, Value)] {
        var config: [(String, Value)] = [
            ("encoding", .string(opts.encoding)), ("model", .string(opts.model)), ("sample_rate", .int(opts.sampleRate)),
            ("mip_opt_out", .bool(opts.mipOptOut)),
        ]
        if opts.version == .v1, let bitRate = opts.bitRate { config.append(("bit_rate", .int(bitRate))) }
        if let speed = opts.speed { config.append(("speed", .float(speed))) }
        return config
    }

    /// The `http_params` dict `ChunkedStream._run` builds.
    public static func httpParams(_ opts: Options) -> [(String, Value)] {
        var params: [(String, Value)] = [
            ("encoding", .string(opts.encoding)), ("container", .string("none")), ("model", .string(opts.model)),
            ("sample_rate", .int(opts.sampleRate)), ("mip_opt_out", .bool(opts.mipOptOut)),
        ]
        if let bitRate = opts.bitRate { params.append(("bit_rate", .int(bitRate))) }
        if let speed = opts.speed { params.append(("speed", .float(speed))) }
        return params
    }

    /// The handshake `_connect_ws` sends.
    public static func socketRequest(_ opts: Options) throws -> URLRequest {
        guard let url = URL(string: deepgramURL(socketConfig(opts), baseURL: opts.baseURL, websocket: true)) else {
            throw APIError.connection("Invalid URL.")
        }
        var request = URLRequest(url: url)
        request.setValue("Token \(opts.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The request `ChunkedStream._run` sends.
    public static func httpRequest(_ opts: Options, text: String) throws -> URLRequest {
        guard let url = URL(string: deepgramURL(httpParams(opts), baseURL: opts.baseURL, websocket: false)) else {
            throw APIError.connection("Invalid URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Token \(opts.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = PyJSON.object([("text", .string(text))]).data(.python)
        request.timeoutInterval = 30
        return request
    }

    /// `_close_ws`: Flush and Close, then a short wait for the server's answer, so no session lingers.
    public static func closeWS(_ ws: any WebSocketConnection) async {
        do {
            try await ws.send(text: flushMessage)
            try await ws.send(text: closeMessage)
            _ = try? await ws.receive(timeout: 1.0)
        } catch {
            // upstream logs "Error during WebSocket close sequence"
        }
        await ws.close()
    }

    // MARK: TTS

    /// `TTS` / `TTSv2`: the options and the pooled sockets (`max_session_duration=3600`).
    public actor Client {
        public private(set) var opts: Options
        private let settings: Locked<Options>
        public let pool: SocketPool
        private let http: any HTTPStreamTransport

        public init(_ opts: Options, transport: any WebSocketTransport, http: any HTTPStreamTransport = URLSessionStreamTransport()) {
            self.opts = opts
            let settings = Locked(opts)
            self.settings = settings
            self.http = http
            pool = SocketPool(maxSessionDuration: 3600, markRefreshedOnGet: false, close: { await DeepgramLiveKit.closeWS($0) }) { timeout in
                let request = try socketRequest(settings.value)
                return try await withStreamTimeout(timeout) { try await transport.connect(request) }
            }
        }

        public var model: String { opts.model }
        public var provider: String { "Deepgram" }

        public func prewarm() async { await pool.prewarm() }

        /// `update_options`: every option here rides on the socket address, so any change drops the pool.
        /// `speed: .some(nil)` leaves the speed out again.
        @discardableResult
        public func updateOptions(model: String? = nil, encoding: String? = nil, sampleRate: Int? = nil, bitRate: Int?? = nil,
                                  speed: Double?? = nil) async throws(InvalidOption) -> Bool {
            var newSpeed: Double?? = nil
            if let speed, let value = speed {
                switch opts.version {
                case .v1: try checkSpeedV1(value); newSpeed = .some(value)
                case .v2: newSpeed = .some(try validatedSpeedV2(value))
                }
            } else if let speed { newSpeed = .some(speed) }
            var changed = false
            if let model { opts.model = model; changed = true }
            if let encoding { opts.encoding = encoding; changed = true }
            if let sampleRate { opts.sampleRate = sampleRate; changed = true }
            if let bitRate { opts.bitRate = bitRate; changed = true }
            if let newSpeed { opts.speed = newSpeed; changed = true }
            if changed {
                let current = opts
                settings.withLock { $0 = current }
                // baked into the socket address, so pooled sockets would serve the old rate or encoding
                await pool.invalidate()
            }
            return changed
        }

        // MARK: ChunkedStream._run

        public func runChunked(_ text: String, output: SegmentOutput, options: APIConnectOptions) async throws {
            let request = try httpRequest(opts, text: text)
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

        /// One turn: each flush ends a word stream, and each word stream runs on a pooled socket in turn.
        public func runStream(input: [StreamInput], output: SegmentOutput, options: APIConnectOptions) async throws {
            let opts = self.opts
            if opts.version == .v2, opts.encoding != "linear16" {
                // only linear16 plays end to end on the streaming path: fail before connecting
                throw InvalidOption(description: "Deepgram Flux TTS streaming only supports 'linear16' encoding, got "
                    + "\(PyString.repr(opts.encoding)). Use synthesize() for compressed batch output.")
            }
            // _tokenize_input: a word stream starts with the first text and ends at a flush
            var wordStreams: [[String]] = []
            var current: BufferedTokenStream?
            var words: [String] = []
            for item in input {
                switch item {
                case .text(let text):
                    if current == nil { current = opts.wordTokenizer.stream(); words = [] }
                    words += try current!.push(text).map(\.token)
                case .flush:
                    if current != nil {
                        words += try current!.endInput().map(\.token)
                        wordStreams.append(words)
                    }
                    current = nil
                }
            }
            do {
                for stream in wordStreams {
                    try await runWS(stream, output: output, options: options)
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

        /// `_run_ws`.
        func runWS(_ words: [String], output: SegmentOutput, options: APIConnectOptions) async throws {
            output.startSegment(segmentID: LiveKitTokenizer.shortUUID())
            let version = opts.version
            try await pool.withConnection(timeout: options.timeout) { ws in
                try await DeepgramLiveKit.exchange(ws, words: words, version: version, output: output, timeout: options.timeout)
            }
        }
    }

    /// The send and receive tasks of `_run_ws` on one socket.
    public static func exchange(_ ws: any WebSocketConnection, words: [String], version: Version, output: SegmentOutput,
                                timeout: Double) async throws {
        let inputSent = Waiter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for word in words {
                    try await ws.send(text: PyJSON.object([("type", "Speak"), ("text", .string("\(word) "))]).encoded())
                    inputSent.succeed()
                }
                // always flush after a segment
                try await ws.send(text: flushMessage)
                inputSent.succeed()
            }
            group.addTask {
                try await inputSent.wait()
                while true {
                    let msg: WebSocketMessage
                    do {
                        msg = try await ws.receive(timeout: timeout)
                    } catch let closed as WebSocketClosed {
                        throw APIError.status("Deepgram websocket connection closed unexpectedly", statusCode: closed.code,
                                              body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                    }
                    switch msg {
                    case .data(let audio):
                        output.push(audio)
                    case .text(let text):
                        let resp = try PyJSON.parse(Data(text.utf8))
                        let type = resp["type"]?.string
                        switch version {
                        case .v1:
                            if type == "Flushed" {
                                output.endSegment()
                                return
                            } else if type == "Error" || type == "error" {
                                throw APIError("Deepgram TTS returned error", body: resp.pythonRepr)
                            }
                            // Warning and Metadata are logged or ignored upstream
                        case .v2:
                            if type == "SpeechMetadata" {
                                // the end of the turn; the Flushed after it is absorbed by the next turn
                                output.endSegment()
                                return
                            } else if type == "Error" || type == "error" {
                                throw APIError("Deepgram Flux TTS returned error", body: resp.pythonRepr)
                            }
                            // Connected, SpeechStarted, Flushed, SessionMetadata and Warning need no action
                        }
                    }
                }
            }
            defer { inputSent.succeed() }
            try await group.waitForAll()
        }
    }

    public typealias StreamInput = ElevenLabsLiveKit.StreamInput
}

// MARK: Our engine

/// Deepgram as a streaming engine: the voice is the model (`aura-2-…` on `/v1/speak`, `flux-…` on
/// `/v2/speak`), each sentence sent word by word on a pooled socket, raw 24 kHz samples back.
public struct DeepgramStreamingEngine: StreamingEngine {
    public let clients: StreamClients
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    /// One sentence at a time: each one on its own socket would open a second Deepgram session.
    public var maxInFlight = 1

    public init(clients: StreamClients = .shared, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep) {
        self.clients = clients
        self.http = http
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
    }

    public var kind: EngineKind { .deepgram }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    public static func options(for voice: VoiceInfo, credentials: Credentials) throws -> DeepgramLiveKit.Options {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        let model = voice.voiceID.isEmpty ? "aura-2-thalia-en" : voice.voiceID
        return try DeepgramLiveKit.Options(version: model.hasPrefix("flux-") ? .v2 : .v1, apiKey: key, model: model,
                                           sampleRate: DeepgramEngine.sampleRate)
    }

    static func clientKey(_ opts: DeepgramLiveKit.Options) -> String {
        ["deepgram", StreamClients.fingerprint(opts.apiKey), opts.baseURL, opts.model, opts.encoding, String(opts.sampleRate)]
            .joined(separator: "|")
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let opts = try Self.options(for: voice, credentials: credentials)
        let streamTransport = self.http
        let client = clients.client(Self.clientKey(opts), transport: ws) {
            DeepgramLiveKit.Client(opts, transport: ws, http: streamTransport)
        }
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

    /// Closes the clients and sockets kept for Deepgram, as when the key is removed or changed.
    public func forget() async {
        for case let client as DeepgramLiveKit.Client in clients.remove(prefix: "deepgram|") { await client.pool.close() }
    }

    /// Warms the sockets of the voices already used with this key; the address names the voice.
    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        let prefix = "deepgram|" + StreamClients.fingerprint(credentials.key.trimmingCharacters(in: .whitespacesAndNewlines))
        for client in clients.clients(withPrefix: prefix, transport: ws) as [DeepgramLiveKit.Client] {
            await client.prewarm()
        }
    }
}
