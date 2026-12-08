// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2025 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-inworld/livekit/plugins/inworld/tts.py.
// Telemetry, metrics and log lines are left out.

import Foundation

/// The Inworld plugin: one shared bidirectional WebSocket with up to five contexts, and the streamed HTTP
/// endpoint that answers in JSON lines.
public enum InworldLiveKit {
    public static let defaultBitRate = 64000
    public static let defaultEncoding = "PCM"
    public static let defaultModel = "inworld-tts-2"
    public static let defaultSampleRate = 24000
    public static let defaultURL = "https://api.inworld.ai/"
    public static let defaultWSURL = "wss://api.inworld.ai/"
    public static let defaultVoice = "Ashley"
    public static let defaultTemperature = 1.0
    public static let defaultSpeakingRate = 1.0
    public static let defaultBufferCharThreshold = 250
    public static let defaultMaxBufferDelayMs = 3000
    public static let numChannels = 1
    public static let defaultTimestampTransportStrategy = "ASYNC"
    public static let handshakeTimeout = 10.0

    public static let encodings = ["LINEAR16", "PCM", "MP3", "OGG_OPUS", "FLAC"]
    public static let timestampTypes = ["TIMESTAMP_TYPE_UNSPECIFIED", "WORD", "CHARACTER"]
    public static let textNormalizations = ["APPLY_TEXT_NORMALIZATION_UNSPECIFIED", "ON", "OFF"]
    public static let timestampTransportStrategies = ["TIMESTAMP_TRANSPORT_STRATEGY_UNSPECIFIED", "SYNC", "ASYNC"]
    public static let deliveryModes = ["DELIVERY_MODE_UNSPECIFIED", "STABLE", "BALANCED", "CREATIVE"]

    /// `USER_AGENT`, sent only with `ProviderIdentity.upstream`.
    public static let upstreamUserAgent = "livekit-agents-py/\(ProviderIdentity.upstreamPluginVersion)"

    public static func userAgent(_ identity: ProviderIdentity) -> String {
        identity == .upstream ? upstreamUserAgent : ProviderIdentity.appName
    }

    /// Python's `ValueError`.
    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `_validate_str_param`: the message lists the valid values sorted, as Python's `sorted()` and list repr.
    public static func validate(_ value: String, _ name: String, _ valid: [String]) throws(InvalidOption) {
        guard valid.contains(value) else {
            throw InvalidOption(description: "Invalid \(name): \(PyString.repr(value)). Must be one of \(PyString.repr(valid.sorted()))")
        }
    }

    /// `_supports_sentence_boundary`.
    public static func supportsSentenceBoundary(_ model: String) -> Bool { model.hasPrefix("inworld-tts-2") }

    /// A `TextNormalization`: a string or a bool.
    public enum TextNormalization: Sendable, Hashable {
        case value(String)
        case flag(Bool)
    }

    /// `_resolve_text_normalization`.
    public static func resolveTextNormalization(_ value: TextNormalization) throws(InvalidOption) -> String {
        switch value {
        case .flag(let on): return on ? "ON" : "OFF"
        case .value(let s):
            try validate(s, "text_normalization", textNormalizations)
            return s
        }
    }

    /// `_TTSOptions`.
    public struct Options: Sendable, Hashable {
        public var model: String
        public var encoding: String
        public var voice: String
        public var sampleRate: Int
        public var bitRate: Int
        public var speakingRate: Double
        public var temperature: Double
        public var language: String?
        public var timestampType: String?
        public var textNormalization: String?
        public var deliveryMode: String?
        public var timestampTransportStrategy: String
        public var bufferCharThreshold: Int?
        public var maxBufferDelayMs: Int
        public var autoModeStrategy: String

        /// `_TTSOptions(...)` as a dataclass: no checks.
        public init(model: String, encoding: String, voice: String, sampleRate: Int, bitRate: Int, speakingRate: Double,
                    temperature: Double, language: String? = nil, timestampType: String? = nil, textNormalization: String? = nil,
                    deliveryMode: String? = nil, timestampTransportStrategy: String = InworldLiveKit.defaultTimestampTransportStrategy,
                    bufferCharThreshold: Int? = nil, maxBufferDelayMs: Int = InworldLiveKit.defaultMaxBufferDelayMs,
                    autoModeStrategy: String = "CLIENT_SEGMENTED") {
            self.model = model
            self.encoding = encoding
            self.voice = voice
            self.sampleRate = sampleRate
            self.bitRate = bitRate
            self.speakingRate = speakingRate
            self.temperature = temperature
            self.language = language
            self.timestampType = timestampType
            self.textNormalization = textNormalization
            self.deliveryMode = deliveryMode
            self.timestampTransportStrategy = timestampTransportStrategy
            self.bufferCharThreshold = bufferCharThreshold
            self.maxBufferDelayMs = maxBufferDelayMs
            self.autoModeStrategy = autoModeStrategy
        }

        /// `mime_type`.
        public var mimeType: String {
            switch encoding {
            case "PCM": "audio/pcm"
            case "MP3": "audio/mpeg"
            case "OGG_OPUS": "audio/ogg"
            case "FLAC": "audio/flac"
            default: "audio/wav"
            }
        }

        /// The audio in our terms.
        public var audioEncoding: AudioEncoding {
            switch encoding {
            case "PCM": .pcm16(sampleRate: sampleRate, channels: numChannels)
            case "MP3": .mp3
            case "OGG_OPUS": .opus
            case "FLAC": .flac
            default: .wav
            }
        }
    }

    /// `TTS.__init__`: the options with its defaults and checks, the authorization, and whether the client cuts
    /// sentences itself (`_client_segmentation`).
    public struct Settings: Sendable {
        public var opts: Options
        public var authorization: String
        public var baseURL: String
        public var wsURL: String
        public var clientSegmentation: Bool
        public var sentenceTokenizer: BlingfireSentenceTokenizer

        public init(apiKey: String, voice: String? = nil, model: String? = nil, encoding: String? = nil, bitRate: Int? = nil,
                    sampleRate: Int? = nil, speakingRate: Double? = nil, temperature: Double? = nil, language: String? = nil,
                    timestampType: String? = nil, textNormalization: TextNormalization? = nil, deliveryMode: String? = nil,
                    timestampTransportStrategy: String? = nil, bufferCharThreshold: Int? = nil, maxBufferDelayMs: Int? = nil,
                    baseURL: String = InworldLiveKit.defaultURL, wsURL: String = InworldLiveKit.defaultWSURL,
                    tokenizer: BlingfireSentenceTokenizer? = nil, retainFormat: Bool? = nil) throws(InvalidOption) {
            if let encoding { try validate(encoding, "encoding", encodings) }
            if let timestampType { try validate(timestampType, "timestamp_type", timestampTypes) }
            let normalization = try textNormalization.map { v throws(InvalidOption) in try resolveTextNormalization(v) }
            if let deliveryMode { try validate(deliveryMode, "delivery_mode", deliveryModes) }
            if let timestampTransportStrategy {
                try validate(timestampTransportStrategy, "timestamp_transport_strategy", timestampTransportStrategies)
            }
            authorization = "Basic \(apiKey)"
            self.baseURL = baseURL
            self.wsURL = wsURL
            opts = Options(model: model ?? defaultModel, encoding: encoding ?? defaultEncoding, voice: voice ?? defaultVoice,
                           sampleRate: sampleRate ?? defaultSampleRate, bitRate: bitRate ?? defaultBitRate,
                           speakingRate: speakingRate ?? defaultSpeakingRate, temperature: temperature ?? defaultTemperature,
                           language: language, timestampType: timestampType, textNormalization: normalization,
                           deliveryMode: deliveryMode,
                           timestampTransportStrategy: timestampTransportStrategy ?? defaultTimestampTransportStrategy,
                           bufferCharThreshold: bufferCharThreshold, maxBufferDelayMs: maxBufferDelayMs ?? defaultMaxBufferDelayMs)
            clientSegmentation = tokenizer != nil || retainFormat == false
            sentenceTokenizer = tokenizer ?? BlingfireSentenceTokenizer(retainFormat: retainFormat ?? true)
        }

        /// `TTSCapabilities(streaming=True, aligned_transcript=…)`.
        public var capabilities: StreamCapabilities {
            StreamCapabilities(streaming: true, alignedTranscript: opts.timestampType != nil && opts.timestampType != "TIMESTAMP_TYPE_UNSPECIFIED")
        }

        /// `SynthesizeStream.__init__`: a model that splits sentences itself gets the text as pushed.
        public var streamOptions: Options {
            var opts = self.opts
            if !clientSegmentation && supportsSentenceBoundary(opts.model) { opts.autoModeStrategy = "SENTENCE_BOUNDARY" }
            return opts
        }

        /// `update_options`, with the same checks.
        public mutating func update(voice: String? = nil, model: String? = nil, encoding: String? = nil, deliveryMode: String? = nil,
                                    timestampType: String? = nil, textNormalization: TextNormalization? = nil) throws(InvalidOption) {
            if let voice { opts.voice = voice }
            if let model { opts.model = model }
            if let encoding { try validate(encoding, "encoding", encodings); opts.encoding = encoding }
            if let timestampType { try validate(timestampType, "timestamp_type", timestampTypes); opts.timestampType = timestampType }
            if let textNormalization { opts.textNormalization = try resolveTextNormalization(textNormalization) }
            if let deliveryMode { try validate(deliveryMode, "delivery_mode", deliveryModes); opts.deliveryMode = deliveryMode }
        }
    }

    /// `urllib.parse.urljoin(base, url)` for the two forms the plugin uses: an absolute path keeps the scheme and
    /// host; a relative one replaces what follows the base's last "/".
    public static func urljoin(_ base: String, _ path: String) -> String {
        if path.hasPrefix("/") {
            guard let schemeEnd = base.range(of: "://") else { return path }
            let rest = base[schemeEnd.upperBound...]
            let host = rest.prefix { $0 != "/" }
            return String(base[..<schemeEnd.upperBound]) + host + path
        }
        guard let slash = base.lastIndex(of: "/") else { return path }
        return String(base[...slash]) + path
    }

    /// The `create` packet `_send_loop` sends for a `_CreateContextMsg`.
    public static func createPacket(_ opts: Options, contextID: String) -> PyJSON {
        var create: [(String, PyJSON)] = [
            ("voiceId", .string(opts.voice)),
            ("modelId", .string(opts.model)),
            ("audioConfig", .object([("audioEncoding", .string(opts.encoding)), ("sampleRateHertz", .int(opts.sampleRate)),
                                     ("bitrate", .int(opts.bitRate)), ("speakingRate", .float(opts.speakingRate))])),
            ("temperature", .float(opts.temperature)),
            ("maxBufferDelayMs", .int(opts.maxBufferDelayMs)),
            ("timestampTransportStrategy", .string(opts.timestampTransportStrategy)),
        ]
        if let language = opts.language { create.append(("language", .string(language))) }
        if let type = opts.timestampType { create.append(("timestampType", .string(type))) }
        if let normalization = opts.textNormalization { create.append(("applyTextNormalization", .string(normalization))) }
        if let mode = opts.deliveryMode { create.append(("deliveryMode", .string(mode))) }
        create.append(("autoMode", true))
        if opts.autoModeStrategy == "SENTENCE_BOUNDARY" { create.append(("autoModeStrategy", .string(opts.autoModeStrategy))) }
        // with SENTENCE_BOUNDARY the threshold also cuts long sentences, so only a set value is sent there
        if let threshold = opts.bufferCharThreshold {
            create.append(("bufferCharThreshold", .int(threshold)))
        } else if opts.autoModeStrategy != "SENTENCE_BOUNDARY" {
            create.append(("bufferCharThreshold", .int(defaultBufferCharThreshold)))
        }
        return .object([("create", .object(create)), ("contextId", .string(contextID))])
    }

    /// The body `ChunkedStream._run` sends to `/tts/v1/voice:stream`.
    public static func httpBody(_ opts: Options, text: String) -> PyJSON {
        var body: [(String, PyJSON)] = [
            ("text", .string(text)),
            ("voiceId", .string(opts.voice)),
            ("modelId", .string(opts.model)),
            ("audioConfig", .object([("audioEncoding", .string(opts.encoding)), ("bitrate", .int(opts.bitRate)),
                                     ("sampleRateHertz", .int(opts.sampleRate)), ("temperature", .float(opts.temperature)),
                                     ("speakingRate", .float(opts.speakingRate))])),
        ]
        if let language = opts.language { body.append(("language", .string(language))) }
        if let type = opts.timestampType { body.append(("timestampType", .string(type))) }
        if let normalization = opts.textNormalization { body.append(("applyTextNormalization", .string(normalization))) }
        if let mode = opts.deliveryMode { body.append(("deliveryMode", .string(mode))) }
        body.append(("timestampTransportStrategy", .string(opts.timestampTransportStrategy)))
        return .object(body)
    }

    /// `_parse_timestamp_info`: word times, then character times, each moved by `cumulativeTime`.
    public static func parseTimestampInfo(_ info: PyJSON, cumulativeTime: Double = 0.0) -> [TimedString] {
        var timed: [TimedString] = []
        if let align = info.getTruthy("wordAlignment") {
            let words = align["words"]?.arrayValue ?? []
            let starts = align["wordStartTimeSeconds"]?.arrayValue ?? []
            let ends = align["wordEndTimeSeconds"]?.arrayValue ?? []
            for (word, (start, end)) in zip(words, zip(starts, ends)) {
                timed.append(TimedString(text: word.string ?? word.pythonRepr, startTime: cumulativeTime + (start.double ?? 0),
                                         endTime: cumulativeTime + (end.double ?? 0)))
            }
        }
        if let align = info.getTruthy("characterAlignment") {
            let chars = align["characters"]?.arrayValue ?? []
            let starts = align["characterStartTimeSeconds"]?.arrayValue ?? []
            let ends = align["characterEndTimeSeconds"]?.arrayValue ?? []
            for (char, (start, end)) in zip(chars, zip(starts, ends)) {
                timed.append(TimedString(text: char.string ?? char.pythonRepr, startTime: cumulativeTime + (start.double ?? 0),
                                         endTime: cumulativeTime + (end.double ?? 0)))
            }
        }
        return timed
    }

    // MARK: connection

    enum ContextState: String, Sendable { case active, creating, closing }

    /// `_ContextInfo`.
    struct ContextInfo {
        var contextID: String
        var state: ContextState
        var emitter: SegmentOutput?
        var waiter: Waiter?
        var segmentStarted = false
        var flushAfterPush = false
        var createdAt: Double
        var closeStartedAt: Double?
        // timestamps restart at 0 after each generation; this keeps them rising within a turn
        var cumulativeTime = 0.0
        var generationEndTime = 0.0
    }

    /// The outbound messages.
    public enum Outbound: Sendable, Hashable {
        case create(contextID: String, opts: Options)
        case sendText(contextID: String, text: String)
        case flush(contextID: String)
        case close(contextID: String, cancel: Bool)
    }

    /// `_InworldConnection`: one WebSocket shared by up to five contexts.
    public actor Connection {
        private let transport: any WebSocketTransport
        private let wsURL: String
        private let authorization: String
        private let identity: ProviderIdentity
        var ws: (any WebSocketConnection)?
        var contexts: [String: ContextInfo] = [:]
        nonisolated let outbound = Chan<Outbound>()
        public private(set) var closed = false
        private var connectTask: Task<Void, Never>?
        private var sendTask: Task<Void, Never>?
        private var recvTask: Task<Void, Never>?
        private var cleanupTask: Task<Void, Never>?
        private let clock: @Sendable () -> Double
        /// `HANDSHAKE_TIMEOUT`, per connection so tests can shorten it.
        var handshakeTimeout = InworldLiveKit.handshakeTimeout
        /// The intervals of the receive wait (60 s), the send poll (1 s) and the stale-context sweep (60 s, 120 s).
        var receiveTimeout = 60.0
        var sendPoll = 1.0
        var cleanupInterval = 60.0
        var staleAfter = 120.0

        public init(transport: any WebSocketTransport, wsURL: String, authorization: String,
                    identity: ProviderIdentity = ProviderIdentity.current,
                    clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
            self.transport = transport
            self.wsURL = wsURL
            self.authorization = authorization
            self.identity = identity
            self.clock = clock
        }

        /// The handshake request; the request id is a new lowercase UUID each time, as `str(uuid.uuid4())`.
        public func connectRequest() throws -> URLRequest {
            guard let url = URL(string: urljoin(wsURL, "/tts/v1/voice:streamBidirectional")) else {
                throw APIError.connection("Invalid URL.")
            }
            var request = URLRequest(url: url)
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue(userAgent(identity), forHTTPHeaderField: "X-User-Agent")
            request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "X-Request-Id")
            return request
        }

        /// `connect(timeout)`: waits for the shared handshake, starting it on the first call. A caller that
        /// times out or is cancelled does not stop it for the others.
        public func connect(timeout: Double) async throws {
            if connectTask == nil { connectTask = Task { await self.openSocket() } }
            let done = handshakeDone
            try await withStreamTimeout(timeout) { try await done.wait() }
        }

        /// Set when the shared handshake has ended, opened or failed.
        nonisolated let handshakeDone = Waiter()

        /// `_connect`: on failure the connection closes and every context fails with `APIConnectionError`.
        private func openSocket() async {
            defer { handshakeDone.succeed() }
            if closed { return }
            do {
                let request = try connectRequest()
                let transport = self.transport
                let socket = try await withStreamTimeout(handshakeTimeout) { try await transport.connect(request) }
                ws = socket
            } catch {
                await handleConnectionError(APIError.connection())
                return
            }
            sendTask = Task { await self.sendLoop() }
            recvTask = Task { await self.recvLoop() }
            cleanupTask = Task { await self.cleanupStaleContexts() }
        }

        /// Sets the socket as a finished handshake would, without starting the loops (for tests).
        func attach(_ socket: any WebSocketConnection) { ws = socket }

        /// `create_context`: registers the context and queues its create message, sent once connected.
        public func createContext(emitter: SegmentOutput, opts: Options) -> (String, Waiter) {
            let contextID = LiveKitTokenizer.shortUUID()
            let waiter = Waiter()
            contexts[contextID] = ContextInfo(contextID: contextID, state: .creating, emitter: emitter, waiter: waiter,
                                              flushAfterPush: opts.encoding == "PCM", createdAt: clock())
            try? outbound.send(.create(contextID: contextID, opts: opts))
            return (contextID, waiter)
        }

        public func sendText(_ contextID: String, _ text: String) {
            try? outbound.send(.sendText(contextID: contextID, text: text))
        }

        public func flushContext(_ contextID: String) {
            try? outbound.send(.flush(contextID: contextID))
        }

        func releaseContext(_ contextID: String) { contexts[contextID] = nil }

        /// `close_context`: with `cancel`, the server stops and drops text it has not said yet.
        public func closeContext(_ contextID: String, cancel: Bool = false) {
            if contexts[contextID] != nil {
                contexts[contextID]?.state = .closing
                contexts[contextID]?.closeStartedAt = clock()
            }
            try? outbound.send(.close(contextID: contextID, cancel: cancel))
        }

        func sendLoop() async {
            do {
                while !closed, let ws {
                    guard let msg = try await outbound.recv(timeout: sendPoll) else { continue }
                    if closed || self.ws == nil { break }
                    let pkt: PyJSON
                    switch msg {
                    case .create(let contextID, let opts):
                        pkt = createPacket(opts, contextID: contextID)
                    case .sendText(let contextID, let text):
                        pkt = .object([("send_text", .object([("text", .string(text))])), ("contextId", .string(contextID))])
                    case .flush(let contextID):
                        pkt = .object([("flush_context", .object([])), ("contextId", .string(contextID))])
                    case .close(let contextID, let cancel):
                        pkt = .object([(cancel ? "cancel_context" : "close_context", .object([])), ("contextId", .string(contextID))])
                    }
                    try await ws.send(text: pkt.encoded(.python))
                }
            } catch {
                // upstream logs "Inworld send loop error"
            }
            if !closed { await handleConnectionError(APIError.connection()) }
        }

        func recvLoop() async {
            do {
                while !closed, let ws {
                    let msg: WebSocketMessage
                    do {
                        msg = try await ws.receive(timeout: receiveTimeout)
                    } catch is StreamTimeout {
                        continue
                    } catch is WebSocketClosed {
                        break
                    }
                    guard case .text(let text) = msg else { continue }
                    let data = try PyJSON.parse(Data(text.utf8))
                    // errors that belong to no context
                    if data.getTruthy("error") != nil { continue }
                    let result = data["result"] ?? .object([])
                    guard case .object = result else { throw APIError("'result' is not a dict") }
                    let contextID = result.getTruthy("contextId")?.string
                    let status = result["status"] ?? .object([])
                    if (status["code"]?.asInt ?? 0) != 0 {
                        let message = status["message"]?.string ?? "Unknown error"
                        if let contextID, let ctx = contexts[contextID] {
                            if let waiter = ctx.waiter, !waiter.isDone { waiter.fail(APIError("Inworld error: \(message)")) }
                            releaseContext(contextID)
                        }
                        continue
                    }
                    guard let contextID, var ctx = contexts[contextID] else { continue }
                    if result.hasKey("contextCreated") {
                        contexts[contextID]?.state = .active
                        continue
                    }
                    if let chunk = result.getTruthy("audioChunk") {
                        if let emitter = ctx.emitter {
                            if !ctx.segmentStarted {
                                emitter.startSegment(segmentID: contextID)
                                ctx.segmentStarted = true
                            }
                            if let info = chunk.getTruthy("timestampInfo") {
                                let timed = parseTimestampInfo(info, cumulativeTime: ctx.cumulativeTime)
                                // the generation's end, for the offset after the next flush
                                if let last = timed.last, let end = last.endTime { ctx.generationEndTime = end }
                                for ts in timed { emitter.pushTimedTranscript(ts) }
                            }
                            if let audio = chunk.getTruthy("audioContent")?.string {
                                emitter.push(Data(base64Encoded: audio) ?? Data())
                                if ctx.flushAfterPush { emitter.flush() }
                            }
                        }
                        contexts[contextID] = ctx
                        continue
                    }
                    if result.hasKey("flushCompleted") {
                        // the end of a generation: later times restart at 0
                        if ctx.generationEndTime > 0 { contexts[contextID]?.cumulativeTime = ctx.generationEndTime }
                        continue
                    }
                    if result.hasKey("contextClosed") {
                        if let waiter = ctx.waiter, !waiter.isDone { waiter.succeed() }
                        releaseContext(contextID)
                        continue
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                // upstream logs "Inworld recv loop error"
            }
            if !closed { await handleConnectionError(APIError.connection()) }
        }

        /// `_cleanup_stale_contexts`: contexts stuck closing for two minutes are let go.
        func cleanupStaleContexts() async {
            while !closed {
                do { try await Task.sleep(for: .seconds(cleanupInterval)) } catch { return }
                sweepStaleContexts()
            }
        }

        func sweepStaleContexts() {
            let now = clock()
            for ctx in contexts.values {
                let closeTime = ctx.closeStartedAt ?? ctx.createdAt
                if ctx.state == .closing && now - closeTime > staleAfter {
                    if let waiter = ctx.waiter, !waiter.isDone { waiter.succeed() }
                    releaseContext(ctx.contextID)
                }
            }
        }

        /// `_handle_connection_error`: fails every context, stops the loops and closes the socket.
        func handleConnectionError(_ error: Error) async {
            for ctx in contexts.values {
                if let waiter = ctx.waiter, !waiter.isDone { waiter.fail(error) }
            }
            contexts = [:]
            closed = true
            // called from inside the send or receive loop, which must not cancel itself; a cancelled task
            // checking itself is harmless here, as each loop ends after this anyway
            for task in [sendTask, recvTask, cleanupTask] { task?.cancel() }
            if let ws { await ws.close() }
        }

        /// `aclose()`.
        public func aclose() async {
            closed = true
            for task in [connectTask, sendTask, recvTask, cleanupTask] {
                task?.cancel()
            }
            for task in [connectTask, sendTask, recvTask, cleanupTask] {
                await task?.value
            }
            for ctx in contexts.values {
                if let waiter = ctx.waiter, !waiter.isDone { waiter.cancel() }
            }
            contexts = [:]
            if let ws {
                await ws.close()
                self.ws = nil
            }
        }

        var contextIDs: Set<String> { Set(contexts.keys) }
        func state(of contextID: String) -> ContextState? { contexts[contextID]?.state }
        func cumulativeTime(of contextID: String) -> Double? { contexts[contextID]?.cumulativeTime }
        func setTimeouts(handshake: Double? = nil, receive: Double? = nil) {
            if let handshake { handshakeTimeout = handshake }
            if let receive { receiveTimeout = receive }
        }
        func runLoops() {
            sendTask = Task { await self.sendLoop() }
            recvTask = Task { await self.recvLoop() }
        }
    }

    // MARK: TTS

    /// `TTS`: the settings and the shared connection, replaced once it has closed.
    public actor Client {
        public private(set) var settings: Settings
        private let transport: any WebSocketTransport
        private let http: any HTTPStreamTransport
        private let identity: ProviderIdentity
        private var connection: Connection?
        private var prewarmTask: Task<Void, Never>?
        private var prewarmRunning = false
        private let makeConnection: @Sendable (Settings) -> Connection

        public init(_ settings: Settings, transport: any WebSocketTransport, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                    identity: ProviderIdentity = ProviderIdentity.current, makeConnection: (@Sendable (Settings) -> Connection)? = nil) {
            self.settings = settings
            self.transport = transport
            self.http = http
            self.identity = identity
            self.makeConnection = makeConnection ?? { s in
                Connection(transport: transport, wsURL: s.wsURL, authorization: s.authorization, identity: identity)
            }
        }

        public var model: String { settings.opts.model }
        public var provider: String { "Inworld" }

        /// `_get_connection`.
        public func currentConnection() async -> Connection {
            if let connection, await !connection.closed { return connection }
            let made = makeConnection(settings)
            connection = made
            return made
        }

        public func update(_ change: (inout Settings) throws(InvalidOption) -> Void) throws(InvalidOption) {
            try change(&settings)
        }

        /// `prewarm()`: one handshake in flight at a time.
        public func prewarm() {
            guard !prewarmRunning else { return }
            prewarmRunning = true
            prewarmTask = Task {
                let connection = await self.currentConnection()
                try? await connection.connect(timeout: APIConnectOptions.default.timeout)
                self.prewarmFinished()
            }
        }

        private func prewarmFinished() { prewarmRunning = false }

        public func aclose() async {
            prewarmTask?.cancel()
            await prewarmTask?.value
            prewarmTask = nil
            if let connection {
                await connection.aclose()
                self.connection = nil
            }
        }

        /// `list_voices(language=)`.
        public func listVoices(language: String? = nil) async throws -> [PyJSON] {
            var address = urljoin(settings.baseURL, "tts/v1/voices")
            if let language, !language.isEmpty {
                address += "?" + PyURLEncode.urlencode([("filter", .string("language=\(language)"))])
            }
            guard let url = URL(string: address) else { throw APIError.connection("Invalid URL.") }
            var request = URLRequest(url: url)
            request.setValue(settings.authorization, forHTTPHeaderField: "Authorization")
            request.setValue(userAgent(identity), forHTTPHeaderField: "X-User-Agent")
            request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "X-Request-Id")
            let (pieces, response) = try await http.stream(request)
            let data = try PyJSON.parse(try await collect(pieces))
            guard (200..<300).contains(response.statusCode) else {
                throw APIError.status(data["message"]?.string ?? "", statusCode: response.statusCode)
            }
            return data["voices"]?.arrayValue ?? []
        }

        // MARK: ChunkedStream._run

        public func runChunked(_ text: String, output: SegmentOutput, options: APIConnectOptions) async throws {
            let opts = settings.opts
            let requestID = UUID().uuidString.lowercased()
            guard let url = URL(string: urljoin(settings.baseURL, "/tts/v1/voice:stream")) else { throw APIError.connection("Invalid URL.") }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(settings.authorization, forHTTPHeaderField: "Authorization")
            request.setValue(userAgent(identity), forHTTPHeaderField: "X-User-Agent")
            request.setValue(requestID, forHTTPHeaderField: "X-Request-Id")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = httpBody(opts, text: text).data(.python)
            do {
                let (pieces, response) = try await http.stream(request)
                guard (200..<300).contains(response.statusCode) else { throw APIError.raisedForStatus(response, requestID: requestID) }
                var pending = Data()
                func handle(_ raw: Data) throws {
                    let line = PyString.strip(String(decoding: raw, as: UTF8.self))
                    if line.isEmpty { return }
                    // a line that is not JSON is logged and skipped upstream
                    guard let data = try? PyJSON.parse(Data(line.utf8)) else { return }
                    if let result = data.getTruthy("result") {
                        if let info = result.getTruthy("timestampInfo") {
                            let timed = parseTimestampInfo(info)
                            if !timed.isEmpty { output.pushTimedTranscript(timed) }
                        }
                        if let audio = result.getTruthy("audioContent")?.string {
                            output.push(Data(base64Encoded: audio) ?? Data())
                            if opts.encoding == "PCM" { output.flush() }
                        }
                    } else if let error = data.getTruthy("error") {
                        throw APIError.status(error["message"]?.string ?? "", statusCode: error["code"]?.asInt ?? -1, requestID: requestID)
                    }
                }
                for try await piece in pieces {
                    pending.append(piece)
                    var cursor = pending.startIndex
                    do {
                        while let newline = pending[cursor...].firstIndex(of: 0x0A) {
                            let next = pending.index(after: newline)
                            let lineBytes = pending[cursor..<next]
                            cursor = next
                            try handle(lineBytes)
                        }
                    } catch {
                        pending = cursor < pending.endIndex ? Data(pending[cursor...]) : Data()
                        throw error
                    }
                    if cursor == pending.endIndex {
                        pending.removeAll(keepingCapacity: true)
                    } else if cursor > pending.startIndex {
                        pending = Data(pending[cursor...])
                    }
                }
                if !pending.isEmpty { try handle(pending) }
            } catch let error as APIError {
                throw error
            } catch let error as URLError where error.code == .timedOut {
                throw APIError.timeout()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw APIError.connection(cause: error)
            }
        }

        // MARK: SynthesizeStream._run

        /// One turn as one context on the shared socket. `settings` are this turn's when the socket is shared by
        /// sessions with other voices (the voice and model travel in each context's create message).
        public func runStream(input: [StreamInput], output: SegmentOutput, options: APIConnectOptions,
                              settings turn: Settings? = nil) async throws {
            let settings = turn ?? self.settings
            let opts = settings.streamOptions
            let tokenizer = settings.sentenceTokenizer
            let connection = await currentConnection()
            let (contextID, waiter) = await connection.createContext(emitter: output, opts: opts)

            func sendText(_ text: String) async {
                // chunked to stay within Inworld's 1000 character limit
                let scalars = PyString.scalars(text)
                var i = 0
                while i < scalars.count {
                    await connection.sendText(contextID, PyString.string(PyString.slice(scalars, i, i + 1000)))
                    i += 1000
                }
            }
            if opts.autoModeStrategy == "SENTENCE_BOUNDARY" {
                // the server buffers partial sentences until it finds a boundary
                for item in input {
                    switch item {
                    case .flush: await connection.flushContext(contextID)
                    case .text(let text): if !text.isEmpty { await sendText(text) }
                    }
                }
                await connection.closeContext(contextID)
            } else {
                var stream = tokenizer.stream()
                var tokens: [TokenData] = []
                for item in input {
                    switch item {
                    case .text(let text): tokens += try stream.push(text)
                    case .flush: tokens += try stream.flush()
                    }
                }
                tokens += try stream.endInput()
                for ev in tokens { await sendText(ev.token) }
                await connection.flushContext(contextID)
                await connection.closeContext(contextID)
            }

            do {
                try await connection.connect(timeout: options.timeout)
                try await withStreamTimeout(options.timeout + 60) { try await waiter.wait() }
            } catch is StreamTimeout {
                await connection.closeContext(contextID, cancel: true)
                finish(waiter, output)
                throw APIError.timeout()
            } catch is CancellationError {
                await connection.closeContext(contextID, cancel: true)
                finish(waiter, output)
                throw CancellationError()
            } catch let error as APIError {
                finish(waiter, output)
                throw error
            } catch {
                await connection.closeContext(contextID, cancel: true)
                finish(waiter, output)
                throw APIError.connection(cause: error)
            }
            finish(waiter, output)
        }

        /// The `finally` of `_run`: nothing awaits the waiter after this, so a later error must not land on it.
        private func finish(_ waiter: Waiter, _ output: SegmentOutput) {
            if !waiter.isDone { waiter.cancel() }
            output.endInput()
        }
    }

    public typealias StreamInput = ElevenLabsLiveKit.StreamInput
}

// MARK: Our engine

/// Inworld as a streaming engine: each sentence is one context on the shared socket, with word times. Our layer
/// over the exact port: the options for a book are picked in `settings(for:)`.
public struct InworldStreamingEngine: StreamingEngine {
    public let clients: StreamClients
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    /// Inworld serves up to five contexts on one socket.
    public var maxInFlight = 3

    public init(clients: StreamClients = .shared, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep) {
        self.clients = clients
        self.http = http
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
    }

    public var kind: EngineKind { .inworld }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: true)
    }

    /// The key as the HTTP engine reads it: the portal's Base64 credential, without a pasted "Basic ".
    static func key(_ credentials: Credentials) throws -> String {
        var key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased().hasPrefix("basic ") { key = String(key.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    /// The settings for a book: word times, the voice's model, and the same MP3 the HTTP engine asks for, so cached
    /// clips match. The language is left to the voice, as the HTTP engine leaves it.
    public static func settings(for voice: VoiceInfo, credentials: Credentials) throws -> InworldLiveKit.Settings {
        try InworldLiveKit.Settings(apiKey: try key(credentials), voice: voice.voiceID,
                                    model: voice.model.isEmpty ? InworldEngine.defaultModel : voice.model,
                                    encoding: "MP3", bitRate: 128_000, timestampType: "WORD")
    }

    static func clientKey(_ settings: InworldLiveKit.Settings) -> String {
        ["inworld", StreamClients.fingerprint(settings.authorization), settings.wsURL].joined(separator: "|")
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let settings = try Self.settings(for: voice, credentials: credentials)
        // one shared socket per key: the voice is chosen per context
        let shared = clients.client(Self.clientKey(settings), transport: ws) {
            InworldLiveKit.Client(settings, transport: ws, http: self.http)
        }
        let encoding = settings.opts.audioEncoding
        let streamSettings = settings
        return StreamedSegmentSession(
            options: options, maxInFlight: maxInFlight, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: encoding, unit: .words, progress: progress, emit: emit)
            },
            run: { segment, _, output in
                try await shared.runStream(input: [.text(segment.text), .flush], output: output, options: options,
                                           settings: streamSettings)
            })
    }

    /// Closes the shared sockets kept for Inworld, as when the key is removed or changed.
    public func forget() async {
        for case let client as InworldLiveKit.Client in clients.remove(prefix: "inworld|") { await client.aclose() }
    }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let settings = try? InworldLiveKit.Settings(apiKey: Self.key(credentials)) else { return }
        let client = clients.client(Self.clientKey(settings), transport: ws) {
            InworldLiveKit.Client(settings, transport: ws, http: self.http)
        }
        await client.prewarm()
    }
}
