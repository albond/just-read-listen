// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-elevenlabs/livekit/plugins/elevenlabs/tts.py, models.py, _utils.py.
// Telemetry, metrics and log lines are left out. Python's dicts are `PyJSON` objects in the same key order, and
// `send_json`/`json=` bodies are encoded as `json.dumps` writes them.

import Foundation
import Synchronization

/// The ElevenLabs plugin: the multi-stream-input WebSocket (one context per turn, several on one socket), its
/// text-to-dialogue variant for the v3 and v4 models, and the streamed HTTP endpoint.
public enum ElevenLabsLiveKit {
    // MARK: models.py

    public static let dialogueModelPrefixes = ["eleven_v3", "eleven_v4"]
    public static let cloneStrengthModelPrefixes = ["eleven_v4"]

    /// `is_dialogue_model`.
    public static func isDialogueModel(_ model: String) -> Bool { dialogueModelPrefixes.contains { model.hasPrefix($0) } }
    /// `supports_clone_strength`.
    public static func supportsCloneStrength(_ model: String) -> Bool { cloneStrengthModelPrefixes.contains { model.hasPrefix($0) } }

    // MARK: constants

    public static let defaultEncoding = "mp3_22050_32"
    public static let defaultVoiceID = "hpp4J3VqNfWAUOO0d1Us"
    public static let apiBaseURLV1 = "https://api.elevenlabs.io/v1"
    public static let authorizationHeader = "xi-api-key"
    public static let wsInactivityTimeout = 180
    public static let defaultModel = "eleven_turbo_v2_5"
    static let dialogueVoiceSettingsFields: Set<String> = ["stability", "similarity_boost", "clone_strength"]
    public static let dialogueKeepAliveInterval = 10.0
    public static let dialogueIdleRetire = 15.0
    public static let dialogueIdlePoll = 1.0
    /// `_utils.TRACE_ID_HEADER`.
    public static let traceIDHeader = "x-trace-id"

    /// `_sample_rate_from_format`.
    public static func sampleRate(fromFormat format: String) -> Int {
        format.split(separator: "_", omittingEmptySubsequences: false).dropFirst().first.flatMap { Int($0) } ?? 0
    }

    /// `_encoding_to_mimetype`.
    public static func mimeType(_ encoding: String) -> String? {
        if encoding.hasPrefix("mp3") { return "audio/mp3" }
        if encoding.hasPrefix("opus") { return "audio/opus" }
        if encoding.hasPrefix("pcm") { return "audio/pcm" }
        return nil
    }

    /// The audio a format gives, in our terms.
    public static func audioEncoding(_ format: String) -> AudioEncoding {
        if format.hasPrefix("pcm") { return .pcm16(sampleRate: sampleRate(fromFormat: format), channels: 1) }
        if format.hasPrefix("opus") { return .opus }
        return .mp3
    }

    // MARK: options

    public struct VoiceSettings: Sendable, Hashable {
        public var stability: Double
        public var similarityBoost: Double
        public var style: Double?
        public var speed: Double?
        public var useSpeakerBoost: Bool?
        public var cloneStrength: Double?

        public init(stability: Double, similarityBoost: Double, style: Double? = nil, speed: Double? = nil,
                    useSpeakerBoost: Bool? = nil, cloneStrength: Double? = nil) {
            self.stability = stability
            self.similarityBoost = similarityBoost
            self.style = style
            self.speed = speed
            self.useSpeakerBoost = useSpeakerBoost
            self.cloneStrength = cloneStrength
        }

        /// `_strip_nones(dataclasses.asdict(settings))`, in field order.
        var strippedDict: [(String, PyJSON)] {
            var out: [(String, PyJSON)] = [("stability", .float(stability)), ("similarity_boost", .float(similarityBoost))]
            if let style { out.append(("style", .float(style))) }
            if let speed { out.append(("speed", .float(speed))) }
            if let useSpeakerBoost { out.append(("use_speaker_boost", .bool(useSpeakerBoost))) }
            if let cloneStrength { out.append(("clone_strength", .float(cloneStrength))) }
            return out
        }
    }

    public struct PronunciationDictionaryLocator: Sendable, Hashable {
        public var pronunciationDictionaryID: String
        public var versionID: String

        public init(pronunciationDictionaryID: String, versionID: String) {
            self.pronunciationDictionaryID = pronunciationDictionaryID
            self.versionID = versionID
        }
    }

    public struct Voice: Sendable, Hashable {
        public var id: String
        public var name: String
        public var category: String
    }

    /// The `word_tokenizer` option: a word or a sentence tokenizer.
    public enum Tokenizer: Sendable {
        case word(BasicWordTokenizer)
        case sentence(BlingfireSentenceTokenizer)

        func stream() -> BufferedTokenStream {
            switch self {
            case .word(let t): t.stream()
            case .sentence(let t): t.stream()
            }
        }

        var isSentence: Bool { if case .sentence = self { true } else { false } }
    }

    /// `_TTSOptions`, filled the way `TTS.__init__` fills it.
    public struct Options: Sendable {
        public var apiKey: String
        public var voiceID: String
        public var voiceSettings: VoiceSettings?
        public var model: String
        public var language: LiveKitLanguageCode?
        public var baseURL: String
        public var encoding: String
        public var sampleRate: Int
        public var streamingLatency: Int?
        public var wordTokenizer: Tokenizer
        public var chunkLengthSchedule: [Int]?
        public var enableSSMLParsing: Bool
        public var enableLogging: Bool
        public var inactivityTimeout: Int
        public var syncAlignment: Bool
        public var applyTextNormalization: String
        public var applyLanguageTextNormalization: Bool?
        public var preferredAlignment: String?
        public var autoMode: Bool?
        public var pronunciationDictionaryLocators: [PronunciationDictionaryLocator]?

        public init(apiKey: String, voiceID: String = defaultVoiceID, voiceSettings: VoiceSettings? = nil,
                    model: String = defaultModel, encoding: String? = nil, baseURL: String? = nil,
                    streamingLatency: Int? = nil, inactivityTimeout: Int = wsInactivityTimeout, autoMode: Bool? = nil,
                    applyTextNormalization: String = "auto", applyLanguageTextNormalization: Bool? = nil,
                    wordTokenizer: Tokenizer? = nil, enableSSMLParsing: Bool = false, enableLogging: Bool = true,
                    chunkLengthSchedule: [Int]? = nil, language: String? = nil, syncAlignment: Bool = true,
                    preferredAlignment: String? = nil, pronunciationDictionaryLocators: [PronunciationDictionaryLocator]? = nil) {
            let encoding = encoding ?? defaultEncoding
            let autoMode = autoMode ?? (chunkLengthSchedule == nil)
            self.apiKey = apiKey
            self.voiceID = voiceID
            self.voiceSettings = voiceSettings
            self.model = model
            self.baseURL = baseURL ?? apiBaseURLV1
            self.encoding = encoding
            self.sampleRate = ElevenLabsLiveKit.sampleRate(fromFormat: encoding)
            self.streamingLatency = streamingLatency
            self.wordTokenizer = wordTokenizer ?? (autoMode ? .sentence(BlingfireSentenceTokenizer())
                                                            : .word(BasicWordTokenizer(ignorePunctuation: false)))
            self.chunkLengthSchedule = chunkLengthSchedule
            self.enableSSMLParsing = enableSSMLParsing
            self.enableLogging = enableLogging
            self.language = language.map(LiveKitLanguageCode.init)
            self.inactivityTimeout = inactivityTimeout
            self.syncAlignment = syncAlignment
            self.autoMode = autoMode
            self.applyTextNormalization = applyTextNormalization
            self.applyLanguageTextNormalization = applyLanguageTextNormalization
            self.preferredAlignment = preferredAlignment
            self.pronunciationDictionaryLocators = pronunciationDictionaryLocators
        }

        /// `TTSCapabilities(streaming=True, aligned_transcript=sync_alignment)`.
        public var capabilities: StreamCapabilities { StreamCapabilities(streaming: true, alignedTranscript: syncAlignment) }

        /// The options a model ignores, as `_warn_if_model_ignores_options` lists them.
        public var ignoredOptions: [String] {
            var ignored: [String] = []
            if let settings = voiceSettings, settings.cloneStrength != nil, !supportsCloneStrength(model) {
                ignored.append("voice_settings.clone_strength")
            }
            guard isDialogueModel(model) else { return ignored }
            if chunkLengthSchedule != nil { ignored.append("chunk_length_schedule") }
            if streamingLatency != nil { ignored.append("streaming_latency") }
            if enableSSMLParsing { ignored.append("enable_ssml_parsing") }
            if applyLanguageTextNormalization != nil { ignored.append("apply_language_text_normalization") }
            if let settings = voiceSettings {
                for (name, _) in settings.strippedDict where !dialogueVoiceSettingsFields.contains(name) {
                    ignored.append("voice_settings.\(name)")
                }
            }
            return ignored
        }
    }

    // MARK: payloads

    static func boolText(_ value: Bool) -> String { value ? "true" : "false" }

    /// `_pronunciation_dictionary_locators_payload`.
    static func locatorsPayload(_ locators: [PronunciationDictionaryLocator]) -> PyJSON {
        .array(locators.map { .object([("pronunciation_dictionary_id", .string($0.pronunciationDictionaryID)),
                                       ("version_id", .string($0.versionID))]) })
    }

    /// `_voice_settings_payload`: nil when no settings were given.
    static func voiceSettingsPayload(_ opts: Options) -> [(String, PyJSON)]? {
        guard let settings = opts.voiceSettings else { return nil }
        var dict = settings.strippedDict
        if !supportsCloneStrength(opts.model) { dict.removeAll { $0.0 == "clone_strength" } }
        return dict
    }

    /// `_build_context_init_packet`.
    public static func contextInitPacket(_ opts: Options, contextID: String) -> PyJSON {
        var pkt: [(String, PyJSON)] = [
            ("text", " "),
            ("voice_settings", .object(voiceSettingsPayload(opts) ?? [])),
            ("context_id", .string(contextID)),
        ]
        if let schedule = opts.chunkLengthSchedule {
            pkt.append(("generation_config", .object([("chunk_length_schedule", .array(schedule.map { .int($0) }))])))
        }
        if let locators = opts.pronunciationDictionaryLocators {
            pkt.append(("pronunciation_dictionary_locators", locatorsPayload(locators)))
        }
        return .object(pkt)
    }

    /// `_dialogue_voice_settings_payload`.
    static func dialogueVoiceSettingsPayload(_ opts: Options) -> [(String, PyJSON)]? {
        guard let vs = opts.voiceSettings else { return nil }
        var settings: [(String, PyJSON)] = [("stability", .float(vs.stability)), ("similarity", .float(vs.similarityBoost))]
        if let clone = vs.cloneStrength, supportsCloneStrength(opts.model) { settings.append(("clone_strength", .float(clone))) }
        return settings
    }

    /// `_build_dialogue_context_init_packet`.
    public static func dialogueContextInitPacket(_ opts: Options, contextID: String) -> PyJSON {
        var pkt: [(String, PyJSON)] = [("context_id", .string(contextID)), ("voices", [.string(opts.voiceID)])]
        if let settings = dialogueVoiceSettingsPayload(opts), !settings.isEmpty { pkt.append(("voice_settings", .object(settings))) }
        if let locators = opts.pronunciationDictionaryLocators {
            pkt.append(("pronunciation_dictionary_locators", locatorsPayload(locators)))
        }
        return .object(pkt)
    }

    /// `_build_synthesize_body`.
    public static func synthesizeBody(_ opts: Options, text: String) -> PyJSON {
        var body: [(String, PyJSON)] = [
            ("text", .string(text)),
            ("model_id", .string(opts.model)),
            ("voice_settings", voiceSettingsPayload(opts).map { .object($0) } ?? .null),
            ("apply_text_normalization", .string(opts.applyTextNormalization)),
        ]
        if let language = opts.language { body.append(("language_code", .string(language.language))) }
        if let normalization = opts.applyLanguageTextNormalization {
            body.append(("apply_language_text_normalization", .bool(normalization)))
        }
        if let locators = opts.pronunciationDictionaryLocators {
            body.append(("pronunciation_dictionary_locators", locatorsPayload(locators)))
        }
        return .object(body)
    }

    /// `_synthesize_url`.
    public static func synthesizeURL(_ opts: Options) -> String {
        var url = "\(opts.baseURL)/text-to-speech/\(opts.voiceID)/stream?"
            + "output_format=\(opts.encoding)&enable_logging=\(boolText(opts.enableLogging))"
        if let latency = opts.streamingLatency { url += "&optimize_streaming_latency=\(latency)" }
        return url
    }

    static func wsBase(_ base: String) -> String {
        base.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
    }

    /// `_multi_stream_url`.
    public static func multiStreamURL(_ opts: Options) -> String {
        var url = "\(wsBase(opts.baseURL))/text-to-speech/\(opts.voiceID)/multi-stream-input?"
        var params: [String] = []
        params.append("model_id=\(opts.model)")
        params.append("output_format=\(opts.encoding)")
        if let language = opts.language { params.append("language_code=\(language.language)") }
        params.append("enable_ssml_parsing=\(boolText(opts.enableSSMLParsing))")
        params.append("enable_logging=\(boolText(opts.enableLogging))")
        params.append("inactivity_timeout=\(opts.inactivityTimeout)")
        params.append("apply_text_normalization=\(opts.applyTextNormalization)")
        if let normalization = opts.applyLanguageTextNormalization {
            params.append("apply_language_text_normalization=\(boolText(normalization))")
        }
        if opts.syncAlignment { params.append("sync_alignment=true") }
        if let autoMode = opts.autoMode { params.append("auto_mode=\(boolText(autoMode))") }
        url += params.joined(separator: "&")
        return url
    }

    /// `_dialogue_synthesize_url`.
    public static func dialogueSynthesizeURL(_ opts: Options) -> String {
        "\(opts.baseURL)/text-to-dialogue/stream?output_format=\(opts.encoding)&enable_logging=\(boolText(opts.enableLogging))"
    }

    /// `_build_dialogue_synthesize_body`.
    public static func dialogueSynthesizeBody(_ opts: Options, text: String) -> PyJSON {
        var body: [(String, PyJSON)] = [
            ("inputs", [.object([("text", .string(text)), ("voice_id", .string(opts.voiceID))])]),
            ("model_id", .string(opts.model)),
            ("apply_text_normalization", .string(opts.applyTextNormalization)),
        ]
        if let settings = dialogueVoiceSettingsPayload(opts), !settings.isEmpty { body.append(("settings", .object(settings))) }
        if let language = opts.language { body.append(("language_code", .string(language.language))) }
        if let locators = opts.pronunciationDictionaryLocators {
            body.append(("pronunciation_dictionary_locators", locatorsPayload(locators)))
        }
        return .object(body)
    }

    /// `_dialogue_multi_stream_url`.
    public static func dialogueMultiStreamURL(_ opts: Options) -> String {
        var url = "\(wsBase(opts.baseURL))/text-to-dialogue/multi-stream-input?"
        var params = ["model_id=\(opts.model)", "output_format=\(opts.encoding)"]
        if let language = opts.language { params.append("language_code=\(language.language)") }
        params.append("enable_logging=\(boolText(opts.enableLogging))")
        params.append("apply_text_normalization=\(opts.applyTextNormalization)")
        if opts.syncAlignment { params.append("sync_alignment=true") }
        url += params.joined(separator: "&")
        return url
    }

    /// `_dict_to_voices_list`.
    public static func voicesList(_ data: PyJSON) -> [Voice] {
        (data["voices"]?.arrayValue ?? []).map {
            Voice(id: $0["voice_id"]?.string ?? "", name: $0["name"]?.string ?? "", category: $0["category"]?.string ?? "")
        }
    }

    // MARK: timing

    /// `_to_timed_words`: words with times, and the text still waiting (the last word may not be complete).
    /// Positions are code points, as Python indexes; an empty timing list raises as Python's `[-1]` would.
    public static func toTimedWords(_ text: String, _ startTimesMs: [Double], _ durationsMs: [Double],
                                    flush: Bool = false) throws -> ([TimedString], String) {
        if text.isEmpty { return ([], "") }
        guard let lastStart = startTimesMs.last, let lastDuration = durationsMs.last else { throw IndexFailure() }
        let timestamps = startTimesMs + [lastStart + lastDuration]
        let scalars = PyString.scalars(text)
        let words = BasicWordTokenizer.splitWords(text, ignorePunctuation: false, splitCharacter: true)
        if words.isEmpty { return ([], text) }
        func at(_ i: Int) throws -> Double {
            guard i >= 0, i < timestamps.count else { throw IndexFailure() }
            return timestamps[i]
        }
        var timed: [TimedString] = []
        let starts = words.map(\.start)
        var end = 0
        for (start, next) in zip(starts.dropLast(), starts.dropFirst()) {
            end = next
            timed.append(TimedString(text: PyString.string(PyString.slice(scalars, start, end)),
                                     startTime: try at(start) / 1000, endTime: try at(end) / 1000))
        }
        if flush {
            let startT = try at(end) / 1000
            let endT = timestamps[timestamps.count - 1] / 1000
            timed.append(TimedString(text: PyString.string(PyString.slice(scalars, end)), startTime: startT, endTime: endT))
            end = scalars.count
        }
        return (timed, PyString.string(PyString.slice(scalars, end)))
    }

    /// Python's `IndexError`.
    public struct IndexFailure: Error, Sendable {}

    /// `list[-n:]`, which for `n == 0` is the whole list.
    static func tail<T>(_ list: [T], _ n: Int) -> [T] {
        n == 0 ? list : Array(list.suffix(n))
    }

    /// `_accumulate_alignment`.
    static func accumulateAlignment(_ stream: StreamState, _ emitter: SegmentOutput, chars: [String]?, starts: [Double]?,
                                    durs: [Double]?) throws {
        guard let chars, let starts, let durs, !chars.isEmpty, !starts.isEmpty, !durs.isEmpty,
              chars.count == starts.count, starts.count == durs.count else { return }
        let words = try stream.state.withLock { s throws -> [TimedString] in
            s.textBuffer += chars.joined()
            for (char, (start, dur)) in zip(chars, zip(starts, durs)) {
                let length = PyString.len(char)
                if length > 1 {
                    s.startTimesMs += Array(repeating: start, count: length - 1)
                    s.durationsMs += Array(repeating: 0, count: length - 1)
                }
                s.startTimesMs.append(start)
                s.durationsMs.append(dur)
            }
            let (timed, rest) = try toTimedWords(s.textBuffer, s.startTimesMs, s.durationsMs)
            s.textBuffer = rest
            let n = PyString.len(rest)
            s.startTimesMs = tail(s.startTimesMs, n)
            s.durationsMs = tail(s.durationsMs, n)
            return timed
        }
        emitter.pushTimedTranscript(words)
    }

    /// `_ogg_end_ms`: the audio end (ms) of the last complete Ogg page, and the bytes left over.
    public static func oggEndMs(_ data: [UInt8]) -> (Double?, [UInt8]) {
        var endMs: Double?
        var pos = 0
        while data.count - pos >= 27 {
            let headerLength = 27 + Int(data[pos + 26])
            if data.count - pos < headerLength { break }
            let pageLength = headerLength + data[(pos + 27)..<(pos + headerLength)].reduce(0) { $0 + Int($1) }
            if data.count - pos < pageLength { break }
            var granule: UInt64 = 0
            for (i, byte) in data[(pos + 6)..<(pos + 14)].enumerated() { granule |= UInt64(byte) << (8 * UInt64(i)) }
            let signed = Int64(bitPattern: granule)
            if signed > 0 { endMs = Double(signed) / 48 }
            pos += pageLength
        }
        return (endMs, Array(data[pos...]))
    }

    /// `_advance_dialogue_clock`.
    static func advanceDialogueClock(_ ctx: inout StreamData, _ opts: Options, audio: Data, alignment: PyJSON?) {
        if audio.isEmpty { return }
        let fmt = opts.encoding.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        if fmt[0] == "pcm" {
            ctx.audioOffsetMs += Double(audio.count) / Double(2 * opts.sampleRate) * 1000
        } else if fmt[0] == "mp3" && fmt.count == 3 {
            ctx.audioOffsetMs += Double(audio.count) * 8 / Double(Int(fmt[2]) ?? 1)
        } else {
            let starts = numbers(alignment?.getTruthy("char_start_times_ms")) ?? []
            let durs = numbers(alignment?.getTruthy("char_durations_ms")) ?? []
            if let s = starts.last, let d = durs.last { ctx.audioOffsetMs += s + d }
            if fmt[0] == "opus" {
                let (endMs, tail) = oggEndMs(ctx.oggTail + [UInt8](audio))
                ctx.oggTail = tail
                if let endMs { ctx.audioOffsetMs = max(ctx.audioOffsetMs, endMs) }
            }
        }
    }

    static func numbers(_ value: PyJSON?) -> [Double]? { value?.arrayValue?.compactMap(\.double) }
    static func strings(_ value: PyJSON?) -> [String]? { value?.arrayValue?.compactMap(\.string) }

    // MARK: stream state

    /// The parts of `SynthesizeStream` the connection reads and writes: the context id, the alignment buffers and
    /// whether audio came. It lives across the retries of one turn, as the stream object does upstream.
    public final class StreamState: Sendable {
        struct State {
            var contextID = ""
            var textBuffer = ""
            var startTimesMs: [Double] = []
            var durationsMs: [Double] = []
            var audioReceived = false
            var connection: Connection?
            var pushedText = ""
        }

        let state = Mutex(State())
        /// `self._conn_options.timeout`.
        public let timeout: Double

        public init(timeout: Double) { self.timeout = timeout }

        public var contextID: String { state.withLock { $0.contextID } }
        public var audioReceived: Bool { state.withLock { $0.audioReceived } }
        public var textBuffer: String { state.withLock { $0.textBuffer } }
    }

    /// `_StreamData`.
    struct StreamData {
        var emitter: SegmentOutput
        var stream: StreamState
        var waiter: Waiter
        var timeoutTimer: Task<Void, Never>?
        var inputClosed = false
        var audioOffsetMs = 0.0
        var oggTail: [UInt8] = []
    }

    /// `_SynthesizeContent` and `_CloseContext`.
    public enum Outbound: Sendable, Hashable {
        case content(contextID: String, text: String, flush: Bool)
        case closeContext(String)
    }

    // MARK: connection

    /// `_Connection` and, with `dialogue`, `_DialogueConnection`: one WebSocket with its send and receive loops,
    /// serving several contexts.
    public actor Connection {
        let opts: Options
        let dialogue: Bool
        private let transport: any WebSocketTransport
        private let identity: ProviderIdentity
        var ws: (any WebSocketConnection)?
        /// aiohttp's `ws.closed`: set when we close it or the server did.
        var wsClosed = false
        public private(set) var isCurrent = true
        var activeContexts: Set<String> = []
        nonisolated let inputQueue = Chan<Outbound>()
        var contextData: [String: StreamData] = [:]
        var sendTask: Task<Void, Never>?
        var recvTask: Task<Void, Never>?
        public private(set) var closed = false
        // _DialogueConnection
        var closingContexts: Set<String> = []
        var lastContextSend: [String: Double] = [:]
        var lastSend: Double
        let clock: @Sendable () -> Double
        /// The module constants, here per connection so tests can shorten them as upstream's tests patch them.
        var keepAliveInterval = ElevenLabsLiveKit.dialogueKeepAliveInterval
        var idleRetire = ElevenLabsLiveKit.dialogueIdleRetire
        var idlePoll = ElevenLabsLiveKit.dialogueIdlePoll

        public init(_ opts: Options, transport: any WebSocketTransport, dialogue: Bool? = nil,
                    identity: ProviderIdentity = ProviderIdentity.current,
                    clock: @escaping @Sendable () -> Double = { ContinuousClock.now.secondsSinceStart }) {
            self.opts = opts
            self.dialogue = dialogue ?? isDialogueModel(opts.model)
            self.transport = transport
            self.identity = identity
            self.clock = clock
            self.lastSend = clock()
        }

        var timeoutLabel: String { dialogue ? "11labs text-to-dialogue" : "11labs tts" }

        public var voiceID: String { opts.voiceID }

        /// `preferred_alignment`.
        public var preferredAlignment: String {
            if let preferred = opts.preferredAlignment { return preferred }
            if let language = opts.language, ["ja", "ko", "zh"].contains(language.language) { return "original" }
            return "normalized"
        }

        public func markNonCurrent() { isCurrent = false }

        public func connectURL() -> String { dialogue ? dialogueMultiStreamURL(opts) : multiStreamURL(opts) }

        /// The handshake request: `ws_connect(url, headers={AUTHORIZATION_HEADER: api_key})`.
        public func connectRequest() throws -> URLRequest {
            guard let url = URL(string: connectURL()) else { throw APIError.connection("Invalid URL.") }
            var request = URLRequest(url: url)
            request.setValue(opts.apiKey, forHTTPHeaderField: authorizationHeader)
            return request
        }

        public func connect() async throws {
            if ws != nil || closed { return }
            let socket = try await transport.connect(try connectRequest())
            if closed {
                await socket.close()
                return
            }
            attach(socket)
        }

        /// Sets the socket and starts the loops, as `connect()` does after the handshake.
        func attach(_ socket: any WebSocketConnection, startLoops: Bool = true) {
            ws = socket
            guard startLoops else { return }
            sendTask = Task { await self.sendLoop() }
            recvTask = Task { await self.recvLoop() }
        }

        /// Waits until the receive loop ends (upstream's `asyncio.wait({conn._recv_task})`).
        public func waitForReceiveLoop() async -> Bool {
            guard let recvTask else { return false }
            await recvTask.value
            return true
        }

        public func registerStream(_ stream: StreamState, emitter: SegmentOutput, waiter: Waiter) {
            contextData[stream.contextID] = StreamData(emitter: emitter, stream: stream, waiter: waiter)
        }

        public func sendContent(contextID: String, text: String, flush: Bool = false) throws {
            if closed || ws == nil || wsClosed { throw APIError.connection("WebSocket connection is closed") }
            try? inputQueue.send(.content(contextID: contextID, text: text, flush: flush))
        }

        public func closeContext(_ contextID: String) throws {
            if closed || ws == nil || wsClosed { throw APIError.connection("WebSocket connection is closed") }
            try? inputQueue.send(.closeContext(contextID))
        }

        private func sendJSON(_ data: PyJSON) async throws {
            guard let ws else { throw APIError.connection("WebSocket connection is closed") }
            try await ws.send(json: data)
            if dialogue { lastSend = clock() }
        }

        func sendLoop() async {
            if dialogue { await dialogueSendLoop() } else { await regularSendLoop() }
        }

        private func regularSendLoop() async {
            do {
                while !closed {
                    let msg: Outbound
                    do { msg = try await inputQueue.recv() } catch is Chan<Outbound>.Closed { break }
                    if ws == nil || wsClosed { break }
                    switch msg {
                    case .content(let contextID, let text, let flush):
                        if !activeContexts.contains(contextID) {
                            try await sendJSON(contextInitPacket(opts, contextID: contextID))
                            activeContexts.insert(contextID)
                        }
                        var pkt: [(String, PyJSON)] = [("text", .string(text)), ("context_id", .string(contextID))]
                        if flush { pkt.append(("flush", true)) }
                        startTimeoutTimer(contextID)
                        try await sendJSON(.object(pkt))
                    case .closeContext(let contextID):
                        if activeContexts.contains(contextID) {
                            markInputClosed(contextID)
                            try await sendJSON(.object([("context_id", .string(contextID)), ("close_context", true)]))
                        }
                    }
                }
            } catch {
                // upstream logs "send loop error"
            }
            if !closed { await aclose() }
        }

        func nextKeepAliveDelay() -> Double {
            let now = clock()
            var nextDue = lastSend + idleRetire
            if !contextData.isEmpty || !activeContexts.isEmpty { nextDue = max(nextDue, now + idlePoll) }
            for contextID in activeContexts.subtracting(closingContexts) {
                let last = lastContextSend[contextID] ?? now
                nextDue = min(nextDue, last + keepAliveInterval)
            }
            return max(0.0, nextDue - now)
        }

        func sendDueKeepAlives() async throws {
            if ws == nil || wsClosed { return }
            let now = clock()
            for contextID in activeContexts.subtracting(closingContexts) {
                let last = lastContextSend[contextID]
                if last == nil || now - last! >= keepAliveInterval {
                    try await sendJSON(.object([("context_id", .string(contextID)), ("keep_alive", true)]))
                    lastContextSend[contextID] = now
                }
            }
        }

        private func dialogueSendLoop() async {
            do {
                while !closed {
                    let received: Outbound?
                    do {
                        received = try await inputQueue.recv(timeout: nextKeepAliveDelay())
                    } catch is Chan<Outbound>.Closed {
                        break
                    }
                    guard let msg = received else {
                        if ws == nil || wsClosed { break }
                        if contextData.isEmpty && activeContexts.isEmpty && clock() >= lastSend + idleRetire {
                            // close before the server does, so the next acquire opens a fresh socket
                            break
                        }
                        try await sendDueKeepAlives()
                        continue
                    }
                    if ws == nil || wsClosed { break }
                    switch msg {
                    case .content(let contextID, let text, let flush):
                        if !activeContexts.contains(contextID) {
                            try await sendJSON(dialogueContextInitPacket(opts, contextID: contextID))
                            activeContexts.insert(contextID)
                        }
                        var pkt: [(String, PyJSON)] = [
                            ("context_id", .string(contextID)),
                            ("inputs", [.object([("text", .string(text)), ("voice_id", .string(opts.voiceID))])]),
                        ]
                        if flush { pkt.append(("flush", true)) }
                        startTimeoutTimer(contextID)
                        try await sendJSON(.object(pkt))
                        lastContextSend[contextID] = clock()
                    case .closeContext(let contextID):
                        if activeContexts.contains(contextID) {
                            closingContexts.insert(contextID)
                            markInputClosed(contextID)
                            try await sendJSON(.object([("context_id", .string(contextID)), ("close_context", true)]))
                        }
                    }
                    try await sendDueKeepAlives()
                }
            } catch {
                // upstream logs "dialogue send loop error"
            }
            if !closed { await aclose() }
        }

        /// One message from the socket, or nil when the socket closed (aiohttp's CLOSE/CLOSED/CLOSING); a failed
        /// socket counts as closed, as aiohttp reports an ERROR and marks it closed.
        private func receiveOne(_ ws: any WebSocketConnection) async throws -> WebSocketMessage? {
            do {
                return try await ws.receive()
            } catch let closed as WebSocketClosed {
                wsClosed = true
                closeCode = closed.code
                return nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                wsClosed = true
                throw SocketFailed()
            }
        }

        struct SocketFailed: Error {}
        private var closeCode: Int?

        func recvLoop() async {
            do {
                while !closed, let ws, !wsClosed {
                    guard let msg = try await receiveOne(ws) else {
                        if !closed && !contextData.isEmpty {
                            throw APIError.status(dialogue ? "ElevenLabs dialogue websocket connection closed unexpectedly"
                                                           : "ElevenLabs websocket connection closed unexpectedly",
                                                  statusCode: closeCode ?? -1)
                        }
                        break
                    }
                    guard case .text(let text) = msg else { continue }
                    let data = try PyJSON.parse(Data(text.utf8))
                    if dialogue {
                        if try handleDialogue(data) { break }
                    } else {
                        if try handleRegular(data) { break }
                    }
                }
            } catch is SocketFailed {
                // the loop ends as when aiohttp closes the socket after an error
            } catch is CancellationError {
                // gracefully_cancel
            } catch {
                for (_, ctx) in contextData {
                    if !ctx.waiter.isDone { ctx.waiter.fail(error) }
                    ctx.timeoutTimer?.cancel()
                }
                contextData = [:]
            }
            if !closed { await aclose() }
        }

        static func errorText(_ value: PyJSON) -> String { value.string ?? value.encoded() }

        /// Returns true when the loop should stop.
        private func handleRegular(_ data: PyJSON) throws -> Bool {
            // ElevenLabs sends snake_case context ids now; older answers use camelCase
            let contextID = data.getTruthy("contextId")?.string ?? data["context_id"]?.string
            let found = contextID.flatMap { contextData[$0] }
            if let error = data.getTruthy("error") {
                if let contextID {
                    if let found, !found.waiter.isDone { found.waiter.fail(APIError(Self.errorText(error))) }
                    cleanupContext(contextID)
                }
                return false
            }
            guard let contextID, var ctx = found else {
                guard let contextID else { return false }
                if data.getTruthy("isFinal") != nil {
                    // the server released the context, keep the drain check working
                    activeContexts.remove(contextID)
                    if !isCurrent && activeContexts.isEmpty { return true }
                }
                return false
            }
            let alignment = preferredAlignment == "normalized" ? data.getTruthy("normalizedAlignment") : data.getTruthy("alignment")
            if let alignment {
                try accumulateAlignment(ctx.stream, ctx.emitter, chars: strings(alignment["chars"]),
                                        starts: numbers(alignment.getTruthy("charStartTimesMs") ?? alignment["charsStartTimesMs"]),
                                        durs: numbers(alignment.getTruthy("charDurationsMs") ?? alignment["charsDurationsMs"]))
            }
            if let audio = data.getTruthy("audio")?.string {
                ctx.emitter.push(Data(base64Encoded: audio) ?? Data())
                ctx.stream.state.withLock { $0.audioReceived = true }
                if let timer = ctx.timeoutTimer {
                    timer.cancel()
                    ctx.timeoutTimer = nil
                    contextData[contextID] = ctx
                }
                if ctx.inputClosed {
                    // the final answer is still pending, keep the idle timeout active
                    startTimeoutTimer(contextID)
                }
            }
            if data.getTruthy("isFinal") != nil, let ctx = contextData[contextID] {
                try finish(ctx, contextID)
                if !isCurrent && activeContexts.isEmpty { return true }
            }
            return false
        }

        private func finish(_ ctx: StreamData, _ contextID: String) throws {
            let (buffer, starts, durs) = ctx.stream.state.withLock { ($0.textBuffer, $0.startTimesMs, $0.durationsMs) }
            let (timed, _) = try toTimedWords(buffer, starts, durs, flush: true)
            ctx.emitter.pushTimedTranscript(timed)
            if !ctx.waiter.isDone { ctx.waiter.succeed() }
            cleanupContext(contextID)
        }

        private func handleDialogue(_ data: PyJSON) throws -> Bool {
            let contextID = data["context_id"]?.string
            let found = contextID.flatMap { contextData[$0] }
            if let error = data.getTruthy("error") {
                if let contextID {
                    if let found, !found.waiter.isDone { found.waiter.fail(APIError(Self.errorText(error))) }
                    cleanupContext(contextID)
                }
                return false
            }
            guard let id = contextID, var ctx = found else {
                guard let contextID else { return false }
                if data.getTruthy("is_final") != nil {
                    // the server released the context, keep the drain check working
                    cleanupContext(contextID)
                    if !isCurrent && activeContexts.isEmpty { return true }
                }
                return false
            }
            let audio = data.getTruthy("audio")?.string.flatMap { Data(base64Encoded: $0) } ?? Data()
            let alignment = data.getTruthy("alignment")
            if let alignment {
                // times restart at 0 on every message: shift them onto the context's clock. `round()` is
                // Python's, which rounds halves to even.
                let starts = numbers(alignment.getTruthy("char_start_times_ms"))
                let offset = ctx.audioOffsetMs
                try accumulateAlignment(ctx.stream, ctx.emitter, chars: strings(alignment["chars"]),
                                        starts: starts.map { $0.map { ($0 + offset).rounded(.toNearestOrEven) } },
                                        durs: numbers(alignment["char_durations_ms"]))
            }
            advanceDialogueClock(&ctx, opts, audio: audio, alignment: alignment)
            if !audio.isEmpty {
                ctx.emitter.push(audio)
                ctx.stream.state.withLock { $0.audioReceived = true }
                if let timer = ctx.timeoutTimer {
                    timer.cancel()
                    ctx.timeoutTimer = nil
                }
            }
            contextData[id] = ctx
            if !audio.isEmpty, ctx.inputClosed { startTimeoutTimer(id) }
            if data.getTruthy("is_final") != nil, let ctx = contextData[id] {
                try finish(ctx, id)
                if !isCurrent && activeContexts.isEmpty { return true }
            }
            return false
        }

        /// `unregister_stream`: messages for the context are no longer routed; it stays closable.
        public func unregisterStream(_ contextID: String) {
            if let ctx = contextData.removeValue(forKey: contextID) { ctx.timeoutTimer?.cancel() }
        }

        func cleanupContext(_ contextID: String) {
            unregisterStream(contextID)
            activeContexts.remove(contextID)
            if dialogue {
                closingContexts.remove(contextID)
                lastContextSend[contextID] = nil
            }
        }

        func startTimeoutTimer(_ contextID: String) {
            guard let ctx = contextData[contextID], ctx.timeoutTimer == nil else { return }
            let timeout = ctx.stream.timeout
            let waiter = ctx.waiter
            let label = timeoutLabel
            let timer = Task {
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                self.onTimeout(contextID, waiter: waiter, label: label, timeout: timeout)
            }
            contextData[contextID]?.timeoutTimer = timer
        }

        private func onTimeout(_ contextID: String, waiter: Waiter, label: String, timeout: Double) {
            if !waiter.isDone { waiter.fail(APIError.timeout("\(label) timed out after \(PyString.repr(timeout)) seconds")) }
            cleanupContext(contextID)
        }

        func markInputClosed(_ contextID: String) {
            guard contextData[contextID] != nil else { return }
            contextData[contextID]?.inputClosed = true
            startTimeoutTimer(contextID)
        }

        public var hasContexts: Bool { !contextData.isEmpty }
        func hasTimer(_ contextID: String) -> Bool { contextData[contextID]?.timeoutTimer != nil }
        func isInputClosed(_ contextID: String) -> Bool { contextData[contextID]?.inputClosed ?? false }
        func setActive(_ contextID: String) { activeContexts.insert(contextID) }
        var activeContextIDs: Set<String> { activeContexts }
        var registeredContextIDs: Set<String> { Set(contextData.keys) }
        func setConstants(keepAlive: Double? = nil, idleRetire: Double? = nil, idlePoll: Double? = nil) {
            if let keepAlive { keepAliveInterval = keepAlive }
            if let idleRetire { self.idleRetire = idleRetire }
            if let idlePoll { self.idlePoll = idlePoll }
        }

        /// `aclose()`.
        public func aclose() async {
            if closed { return }
            closed = true
            inputQueue.close()
            for (_, ctx) in contextData {
                // do not cancel the future: pending tasks are aborted with an error
                if !ctx.waiter.isDone { ctx.waiter.fail(APIError.status("connection closed")) }
                ctx.timeoutTimer?.cancel()
            }
            contextData = [:]
            if let ws {
                wsClosed = true
                await ws.close()
            }
            sendTask?.cancel()
            recvTask?.cancel()
            ws = nil
        }
    }

    // MARK: TTS

    /// `TTS`: the options, the current connection and the prewarm task.
    public actor Client {
        public private(set) var opts: Options
        private let transport: any WebSocketTransport
        private let http: any HTTPStreamTransport
        private var current: Connection?
        private let lock = AsyncLock()
        private var closingConnections: [Task<Void, Never>] = []
        private var prewarmTask: Task<Void, Never>?
        private var optsRevision = 0
        private let sleep: RetryLoop.Sleep
        /// Makes each connection (upstream's `_Connection(opts, session)` / `_DialogueConnection`); tests replace it.
        private let makeConnection: @Sendable (Options) -> Connection
        /// Opens a connection (upstream's `conn.connect()`).
        private let connectConnection: @Sendable (Connection) async throws -> Void

        public init(_ opts: Options, transport: any WebSocketTransport, http: any HTTPStreamTransport = URLSessionStreamTransport(),
                    sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                    makeConnection: (@Sendable (Options) -> Connection)? = nil,
                    connect: (@Sendable (Connection) async throws -> Void)? = nil) {
            self.opts = opts
            self.transport = transport
            self.http = http
            self.sleep = sleep
            self.makeConnection = makeConnection ?? { Connection($0, transport: transport) }
            self.connectConnection = connect ?? { try await $0.connect() }
        }

        public var model: String { opts.model }
        public var provider: String { "ElevenLabs" }

        /// `update_options`: a change makes the current connection drain and the next turn open a new one.
        public func updateOptions(voiceID: String? = nil, voiceSettings: VoiceSettings? = nil, model: String? = nil,
                                  language: String? = nil, pronunciationDictionaryLocators: [PronunciationDictionaryLocator]? = nil) async {
            var changed = false
            if let model, model != opts.model { opts.model = model; changed = true }
            if let voiceID, voiceID != opts.voiceID { opts.voiceID = voiceID; changed = true }
            if let voiceSettings { opts.voiceSettings = voiceSettings; changed = true }
            if let language {
                let code = LiveKitLanguageCode(language)
                if code != opts.language { opts.language = code; changed = true }
            }
            if let pronunciationDictionaryLocators { opts.pronunciationDictionaryLocators = pronunciationDictionaryLocators; changed = true }
            if changed {
                optsRevision += 1
                if let current {
                    await current.markNonCurrent()
                    self.current = nil
                }
            }
        }

        /// `_current_connection()`: the connection, how long it took, and whether it was reused.
        public func currentConnection() async throws -> (Connection, Double, Bool) {
            await lock.lock()
            defer { lock.unlock() }
            let started = ContinuousClock.now
            while true {
                if let current {
                    let usable = await current.isCurrent
                    let closed = await current.closed
                    if usable && !closed { return (current, 0.0, true) }
                }
                let revision = optsRevision
                let conn = makeConnection(opts)
                try await connectConnection(conn)
                if revision != optsRevision {
                    await conn.aclose()
                    continue
                }
                current = conn
                return (conn, started.duration(to: .now).seconds, false)
            }
        }

        /// `_discard_connection`: no new stream gets it; closed at once when no other stream is on it.
        public func discardConnection(_ conn: Connection) async {
            await conn.markNonCurrent()
            if current === conn { current = nil }
            let closed = await conn.closed
            let busy = await conn.hasContexts
            if !closed && !busy {
                closingConnections.append(Task { await conn.aclose() })
            }
        }

        /// `prewarm()`: opens the socket before the first turn.
        public func prewarm() {
            if prewarmTask == nil || !prewarmRunning {
                prewarmRunning = true
                prewarmTask = Task {
                    await self.runPrewarm()
                    self.prewarmFinished()
                }
            }
        }

        private var prewarmRunning = false
        private func prewarmFinished() { prewarmRunning = false }

        func prewarmDone() async { await prewarmTask?.value }

        /// Ours: stops a prewarm that is still trying, so it does not go on trying for as long as the app runs.
        public func stopPrewarm() {
            prewarmTask?.cancel()
        }

        /// Ours: true while a prewarm is still running. For tests.
        public var isPrewarming: Bool { prewarmRunning }

        /// `_run_prewarm`: retries with a doubling wait (1 s to 30 s) and stops on a status error that is not
        /// retryable. A text-to-dialogue socket retires itself when unused, so it is opened again when it does.
        private func runPrewarm() async {
            var retryDelay = 1.0
            let maxRetryDelay = 30.0
            while !Task.isCancelled {
                do {
                    let (conn, _, _) = try await currentConnection()
                    retryDelay = 1.0
                    if !isDialogueModel(opts.model) { return }
                    if await !conn.waitForReceiveLoop() { return }
                } catch is CancellationError {
                    return
                } catch let error as APIError where error.statusCode != nil {
                    if !error.retryable { return }
                    do { try await sleep(retryDelay) } catch { return }
                    retryDelay = min(retryDelay * 2, maxRetryDelay)
                } catch {
                    do { try await sleep(retryDelay) } catch { return }
                    retryDelay = min(retryDelay * 2, maxRetryDelay)
                }
            }
        }

        public func aclose() async {
            if let prewarmTask {
                prewarmTask.cancel()
                await prewarmTask.value
                self.prewarmTask = nil
            }
            if let current {
                await current.aclose()
                self.current = nil
            }
            for task in closingConnections { await task.value }
            closingConnections = []
        }

        public var closingConnectionCount: Int { closingConnections.count }

        // MARK: SynthesizeStream._run

        /// `SynthesizeStream._run`: one turn on the shared socket. `input` is what was pushed (text pieces and
        /// flushes); the input is ended after it.
        public func runStream(_ stream: StreamState, input: [StreamInput], output: SegmentOutput,
                              options: APIConnectOptions) async throws {
            let opts = self.opts
            let contextID = LiveKitTokenizer.shortUUID()
            let previous = stream.state.withLock { s -> Connection? in
                s.contextID = contextID
                s.textBuffer = ""
                s.startTimesMs = []
                s.durationsMs = []
                s.pushedText = input.compactMap(\.text).joined()
                return s.connection
            }
            output.startSegment(segmentID: contextID)
            stream.state.withLock { $0.audioReceived = false }
            if let previous {
                // a retry: the previous attempt produced no usable audio on this socket
                await discardConnection(previous)
                stream.state.withLock { $0.connection = nil }
            }

            let connection: Connection
            do {
                connection = try await withStreamTimeout(options.timeout) { try await self.currentConnection().0 }
            } catch is StreamTimeout {
                throw APIError.timeout()
            } catch let error as APIError where error.statusCode != nil {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw APIError.connection("could not connect to ElevenLabs", cause: error)
            }
            stream.state.withLock { $0.connection = connection }
            let waiter = Waiter()
            await connection.registerStream(stream, emitter: output, waiter: waiter)
            let contextClosed = Mutex(false)

            let flushOnChunk = opts.wordTokenizer.isSentence && opts.autoMode == true
            let sender = Task {
                var tokenizer = opts.wordTokenizer.stream()
                var xmlContent: [String] = []
                func send(_ tokens: [TokenData]) async throws {
                    for data in tokens {
                        var text = data.token
                        // send xml tags fully formed
                        let xmlStart = ["<phoneme", "<break"]
                        let xmlEnd = ["</phoneme>", "/>"]
                        if (opts.enableSSMLParsing && xmlStart.contains(where: { text.hasPrefix($0) })) || !xmlContent.isEmpty {
                            xmlContent.append(text)
                            if xmlEnd.contains(where: { text.contains($0) }) {
                                if case .word(let words) = opts.wordTokenizer {
                                    text = words.formatWords(xmlContent)
                                } else {
                                    text = xmlContent.joined(separator: " ")
                                }
                                xmlContent = []
                            } else {
                                continue
                            }
                        }
                        // must always end with a space; with auto_mode each sentence is flushed
                        try await connection.sendContent(contextID: contextID, text: "\(text) ", flush: flushOnChunk)
                    }
                }
                do {
                    for item in input {
                        switch item {
                        case .text(let piece): try await send(try tokenizer.push(piece))
                        case .flush: try await send(try tokenizer.flush())
                        }
                    }
                    try await send(try tokenizer.endInput())
                    // upstream warns when the stream ended with incomplete xml content
                    try await connection.sendContent(contextID: contextID, text: "", flush: true)
                    try await connection.closeContext(contextID)
                    contextClosed.withLock { $0 = true }
                } catch {
                    // an error here is not awaited upstream; the waiter reports the failure
                }
            }

            // the attempt failed on this socket: an error, a timeout, or a context that finished without audio.
            // An interrupted stream is not a failure and keeps the socket.
            var failed = false
            var thrown: Error?
            do {
                try await waiter.wait()
                failed = !PyString.strip(stream.state.withLock { $0.pushedText }).isEmpty && !stream.audioReceived
            } catch is CancellationError {
                thrown = CancellationError()
            } catch let error as APIError where error.statusCode != nil {
                failed = true
                thrown = error
            } catch {
                failed = true
                thrown = APIError.status("Could not synthesize", cause: error)
            }
            // the connection is shared: unregister first so later audio is not pushed into an ended segment
            await connection.unregisterStream(contextID)
            output.endSegment()
            sender.cancel()
            await sender.value
            if !contextClosed.withLock({ $0 }) { try? await connection.closeContext(contextID) }
            if failed {
                await discardConnection(connection)
                stream.state.withLock { $0.connection = nil }
            }
            if let thrown { throw thrown }
        }

        // MARK: ChunkedStream._run

        /// `ChunkedStream._run`: one request to the streamed HTTP endpoint.
        public func runChunked(_ text: String, output: SegmentOutput, options: APIConnectOptions) async throws {
            let opts = self.opts
            let url: String
            let body: PyJSON
            if isDialogueModel(opts.model) {
                url = dialogueSynthesizeURL(opts)
                body = dialogueSynthesizeBody(opts, text: text)
            } else {
                url = synthesizeURL(opts)
                body = synthesizeBody(opts, text: text)
            }
            try await ElevenLabsLiveKit.runChunked(url: url, body: body, apiKey: opts.apiKey, http: http, output: output,
                                                   options: options)
        }

        /// `list_voices()`.
        public func listVoices() async throws -> [Voice] {
            guard let url = URL(string: "\(opts.baseURL)/voices") else { throw APIError.connection("Invalid URL.") }
            var request = URLRequest(url: url)
            request.setValue(opts.apiKey, forHTTPHeaderField: authorizationHeader)
            let (pieces, _) = try await http.stream(request)
            return voicesList(try PyJSON.parse(try await collect(pieces)))
        }
    }

    /// What was pushed into a stream: text, or a flush.
    public enum StreamInput: Sendable, Hashable {
        case text(String)
        case flush

        var text: String? { if case .text(let t) = self { t } else { nil } }
    }

    /// The HTTP request `ChunkedStream._run` sends.
    public static func chunkedRequest(url: String, body: PyJSON, apiKey: String, options: APIConnectOptions) throws -> URLRequest {
        guard let address = URL(string: url) else { throw APIError.connection("Invalid URL.") }
        var request = URLRequest(url: address)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: authorizationHeader)
        // aiohttp's `json=` sets the type and writes `json.dumps(body)`
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.data(.python)
        // ClientTimeout(total=30, sock_connect=conn_options.timeout)
        request.timeoutInterval = 30
        return request
    }

    static func runChunked(url: String, body: PyJSON, apiKey: String, http: any HTTPStreamTransport, output: SegmentOutput,
                           options: APIConnectOptions) async throws {
        let request = try chunkedRequest(url: url, body: body, apiKey: apiKey, options: options)
        do {
            let (pieces, response) = try await http.stream(request)
            guard (200..<300).contains(response.statusCode) else {
                throw APIError.raisedForStatus(response, requestID: response.value(forHTTPHeaderField: traceIDHeader))
            }
            let contentType = (response.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if !contentType.hasPrefix("audio/") {
                let content = String(decoding: try await collect(pieces), as: UTF8.self)
                throw APIError("11labs returned non-audio data", body: content)
            }
            for try await piece in pieces { output.push(piece) }
            output.flush()
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw APIError.timeout(cause: error)
        } catch {
            throw APIError.connection(cause: error)
        }
    }
}

extension ContinuousClock.Instant {
    /// Seconds since an arbitrary fixed start: a monotonic clock like the event loop's `time()`.
    public var secondsSinceStart: Double {
        let d = self - ContinuousClock.Instant.reference
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    static let reference = ContinuousClock.now
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

// MARK: Our engine

/// ElevenLabs as a streaming engine: each sentence is one context on the shared multi-stream-input socket. Our
/// layer over the exact port: it picks the options for a book (see `options(for:)`).
public struct ElevenLabsStreamingEngine: StreamingEngine {
    public let clients: StreamClients
    public let http: any HTTPStreamTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    /// Sentences made ahead of the one playing; ElevenLabs allows several contexts on one socket.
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

    public var kind: EngineKind { .elevenLabs }

    /// The audio asked for: the same mp3 the HTTP engine asks for, so cached clips match in quality and size.
    public static let bookEncoding = "mp3_44100_128"

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: true)
    }

    /// The options for a book: the voice's model (the HTTP engine's default when it has none), the language only
    /// for models that take it, numbers read as words on Flash, and the alignment of the original text, since the
    /// highlight follows the book's own words.
    public static func options(for voice: VoiceInfo, language: String, credentials: Credentials) throws -> ElevenLabsLiveKit.Options {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        let model = voice.model.isEmpty ? ElevenLabsEngine.defaultModel : voice.model
        let known = ElevenLabsEngine.models.first { $0.id == model }
        let takesLanguage = known?.takesLanguage ?? (model != ElevenLabsEngine.defaultModel)
        let base = LanguageTag.base(language)
        let normalize = known?.needsNormalization ?? model.contains("flash")
        return ElevenLabsLiveKit.Options(
            apiKey: key, voiceID: voice.voiceID, model: model, encoding: bookEncoding,
            baseURL: "https://\(ElevenLabsEngine.host(credentials))/v1",
            applyTextNormalization: normalize ? "on" : "auto",
            language: takesLanguage && base.count == 2 ? base : nil,
            preferredAlignment: "original")
    }

    static func clientKey(_ opts: ElevenLabsLiveKit.Options) -> String {
        ["elevenlabs", StreamClients.fingerprint(opts.apiKey), opts.baseURL, opts.voiceID, opts.model, opts.encoding,
         opts.language?.code ?? "", opts.applyTextNormalization].joined(separator: "|")
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let opts = try Self.options(for: voice, language: language, credentials: credentials)
        let streamTransport = self.http
        let client = clients.client(Self.clientKey(opts), transport: ws) {
            ElevenLabsLiveKit.Client(opts, transport: ws, http: streamTransport)
        }
        let encoding = ElevenLabsLiveKit.audioEncoding(opts.encoding)
        let states = Mutex<[String: ElevenLabsLiveKit.StreamState]>([:])
        return StreamedSegmentSession(
            options: options, maxInFlight: maxInFlight, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: encoding, progress: progress, emit: emit)
            },
            run: { segment, _, output in
                let state = states.withLock { map in
                    if let existing = map[segment.id] { return existing }
                    let made = ElevenLabsLiveKit.StreamState(timeout: options.timeout)
                    map[segment.id] = made
                    return made
                }
                try await client.runStream(state, input: [.text(segment.text), .flush], output: output, options: options)
            },
            // a segment's state lives across its tries only
            onSegmentEnd: { id in states.withLock { _ = $0.removeValue(forKey: id) } })
    }

    /// Ours: how long a prewarm may keep trying before it is stopped. Upstream's prewarm tries again until it
    /// succeeds, which here would go on in the background for as long as the app runs when there is no network.
    public static let prewarmWindow = 60.0

    /// Closes the clients and sockets kept for ElevenLabs, as when the key is removed or changed.
    public func forget() async {
        for case let client as ElevenLabsLiveKit.Client in clients.remove(prefix: "elevenlabs|") { await client.aclose() }
    }

    /// Warms the sockets of the voices already used with this key; a socket's address names its voice, so a voice
    /// not used yet has none to warm.
    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        let prefix = "elevenlabs|" + StreamClients.fingerprint(credentials.key.trimmingCharacters(in: .whitespacesAndNewlines))
        let window = Self.prewarmWindow
        for client in clients.clients(withPrefix: prefix, transport: ws) as [ElevenLabsLiveKit.Client] {
            await client.prewarm()
            Task {
                try? await Task.sleep(for: .seconds(window))
                await client.stopPrewarm()
            }
        }
    }
}
