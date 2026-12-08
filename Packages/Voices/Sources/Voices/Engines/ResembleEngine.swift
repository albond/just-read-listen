// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2025 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-resemble/livekit/plugins/resemble/tts.py and models.py.
// The voice list, the key check and the mapping to our errors are ours.

import Foundation

/// Resemble: whole WAV clips over REST (`ChunkedStream`) and MP3 over the streaming WebSocket
/// (`SynthesizeStream`, which needs a Business plan). No word times.
public struct ResembleEngine: CloudEngine, StreamingEngine {
    public static let websocketURL = "wss://websocket.cluster.resemble.ai/stream"
    public static let restURL = "https://f.cluster.resemble.ai/synthesize"
    public static let defaultVoiceUUID = "55592656"
    /// `TTSModels`.
    public static let models = ["chatterbox", "chatterbox-turbo"]
    /// Ours: where the account's voices are listed.
    public static let voicesURL = "https://app.resemble.ai/api/v2/voices"

    public var kind: EngineKind { .resemble }
    /// Ours: one book sentence per request (Resemble takes up to 3000 characters).
    public var maxCharacters: Int { 2000 }

    /// `sample_rate`, 44100 by default.
    public var sampleRate: Int
    /// The default model; nil sends none, as upstream's default.
    public var model: String?

    public var pools: SocketPools

    public init(sampleRate: Int = 44100, model: String? = nil, pools: SocketPools = .shared) {
        self.sampleRate = sampleRate
        self.model = model
        self.pools = pools
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    func settings(for voice: VoiceInfo) -> (voiceUUID: String, model: String?) {
        (voice.voiceID.isEmpty ? Self.defaultVoiceUUID : voice.voiceID, voice.model.isEmpty ? model : voice.model)
    }

    // MARK: ChunkedStream

    /// The payload `ChunkedStream._run` posts.
    public static func restBody(text: String, voiceUUID: String, sampleRate: Int, model: String?) -> PyJSON {
        var payload: [(String, PyJSON)] = [
            ("voice_uuid", .string(voiceUUID)),
            ("data", .string(text)),
            ("sample_rate", .int(sampleRate)),
            ("precision", "PCM_16"),
        ]
        if let model { payload.append(("model", .string(model))) }
        return .object(payload)
    }

    public static func restRequest(text: String, voiceUUID: String, sampleRate: Int, model: String?, apiKey: String) -> URLRequest {
        var request = URLRequest(url: URL(string: restURL)!, timeoutInterval: ProviderHTTP.totalTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = restBody(text: text, voiceUUID: voiceUUID, sampleRate: sampleRate, model: model).data(.python)
        return request
    }

    /// `ChunkedStream._run`. A `success: false` answer raises `APIError`, which upstream's last `except Exception`
    /// turns into `APIConnectionError()`, as it does any reading error.
    public static func chunked(text: String, voiceUUID: String, sampleRate: Int, model: String?, apiKey: String,
                               transport: any HTTPTransport) async throws -> Data {
        let request = restRequest(text: text, voiceUUID: voiceUUID, sampleRate: sampleRate, model: model, apiKey: apiKey)
        let data: Data
        do {
            data = try await ProviderHTTP.send(request, transport: transport).0
        } catch {
            switch error {
            case .timeout: throw APIError.timeout()
            case .response(let status, let message, let headers, _):
                var api = APIError.status(message, statusCode: status)
                api.retryAfter = headers["retry-after"].flatMap(retryAfterSeconds)
                throw api
            case .other(let cause): throw APIError.connection(cause: cause)
            }
        }
        do {
            let answer = try PyJSON.parse(data)
            if !(answer["success"]?.pyTruthy ?? false) {
                let issues = answer["issues"]?.arrayValue?.map { $0.string ?? PyCompat.repr($0) } ?? ["Unknown error"]
                throw APIError("Resemble API returned failure: \(issues.joined(separator: "; "))", body: answer.encoded())
            }
            guard let audio = answer["audio_content"]?.string else { throw EngineError.badResponse("'audio_content'") }
            return try PyCompat.b64decode(audio)
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let (voiceUUID, model) = settings(for: request.voice)
        let rate = sampleRate
        let audio = try await ProviderErrors.mapped {
            try await Self.chunked(text: request.text, voiceUUID: voiceUUID, sampleRate: rate, model: model, apiKey: key, transport: transport)
        }
        var segment = SegmentAudio()
        if !audio.isEmpty { segment.pieces = [audio] }
        return ProviderClip.make(segment, encoding: .wav, text: request.text)
    }

    // MARK: SynthesizeStream

    public static let sentenceTokenizer = BlingfireSentenceTokenizer()

    public static func socketRequest(apiKey: String) -> URLRequest {
        var request = URLRequest(url: URL(string: websocketURL)!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The message `_send_task` writes for the `index`-th sentence (counted from 1).
    public static func socketPayload(token: String, index: Int, voiceUUID: String, sampleRate: Int, model: String?) -> String {
        var payload: [(String, PyJSON)] = [
            ("voice_uuid", .string(voiceUUID)),
            ("data", .string(token)),
            ("request_id", .int(index)),
            ("sample_rate", .int(sampleRate)),
            ("precision", "PCM_16"),
            ("output_format", "mp3"),
        ]
        if let model { payload.append(("model", .string(model))) }
        return PyJSON.object(payload).encoded()
    }

    /// `_run_ws` for one segment on a pooled socket: every sentence sent, then audio read until the `audio_end`
    /// of the last one. Every failure becomes `APIConnectionError()`, as upstream's `_run` wraps them.
    public static func run(text: String, voiceUUID: String, sampleRate: Int, model: String?, socket: any WebSocketConnection,
                           progress: RetryLoop.StreamAttempt,
                           timeout: Double = APIConnectOptions.default.timeout) async throws -> SegmentAudio {
        var audio = SegmentAudio()
        do {
            var lastIndex = 0
            for token in ProviderSessions.tokens(sentenceTokenizer, text) {
                lastIndex += 1
                try await socket.send(text: socketPayload(token: token, index: lastIndex, voiceUUID: voiceUUID,
                                                          sampleRate: sampleRate, model: model))
            }
            while true {
                let message: WebSocketMessage
                do {
                    message = try await socket.receive(timeout: timeout)
                } catch let closed as WebSocketClosed {
                    throw APIError.status("Resemble connection closed unexpectedly", statusCode: closed.code == 0 ? -1 : closed.code,
                                          body: "msg.data=\(closed.code) msg.extra=\(PyString.repr(closed.reason))")
                }
                guard let textMessage = ProviderSessions.text(message) else { continue }
                let data = try PyCompat.loads(textMessage)
                switch data["type"]?.string {
                case "audio":
                    if let content = data["audio_content"], content.pyTruthy, let value = content.string {
                        audio.push(try PyCompat.b64decode(value), progress: progress, bytesPerSecond: nil)
                    }
                case "audio_end":
                    guard let index = data["request_id"] else { throw EngineError.badResponse("'request_id'") }
                    if index.pyInt == lastIndex { return audio }
                default:
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    func pool(key: String, credentials: Credentials, ws: any WebSocketTransport, options: APIConnectOptions) -> WebSocketPool {
        pools.pool(kind: kind, credentials: credentials, settings: Self.websocketURL, transport: ws, options: options,
                                maxSessionDuration: nil, markRefreshedOnGet: false) { Self.socketRequest(apiKey: key) }
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        return ProviderSessions.segments(pool: pool(key: key, credentials: credentials, ws: ws, options: connect),
                                         options: connect) { socket, request, progress in
            let (voiceUUID, model) = base.settings(for: request.voice)
            let audio = try await Self.run(text: request.text, voiceUUID: voiceUUID, sampleRate: base.sampleRate, model: model,
                                           socket: socket, progress: progress, timeout: connect.timeout)
            return ProviderClip.make(audio, encoding: .mp3, text: request.text)
        }
    }

    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.close(kind: kind) }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? Self.key(credentials) else { return }
        await pool(key: key, credentials: credentials, ws: ws, options: .default).prewarm()
    }

    // MARK: Ours: key check, voices

    func voicePage(_ page: Int, key: String, transport: any HTTPTransport) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: Self.voicesURL + "?" + PyURLEncode.urlencode([("page", .int(page)), ("page_size", 1000)]))!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await transport.checked(request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.badResponse("The voice list was not understood.")
        }
        return object
    }

    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        _ = try await voicePage(1, key: try Self.key(credentials), transport: transport)
        return ServiceStatus(ok: true, message: "Key works")
    }

    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        let key = try Self.key(credentials)
        var result: [VoiceInfo] = []
        var page = 1
        while page <= 20 {
            let object = try await voicePage(page, key: key, transport: transport)
            for item in object["items"] as? [[String: Any]] ?? [] {
                guard let uuid = item["uuid"] as? String, !uuid.isEmpty else { continue }
                var languages = (item["supported_languages"] as? [String]) ?? []
                if languages.isEmpty, let language = item["default_language"] as? String ?? item["language"] as? String, !language.isEmpty {
                    languages = [language]
                }
                let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? uuid
                result.append(VoiceInfo(engine: .resemble, voiceID: uuid, name: name, languages: languages,
                                        detail: item["voice_type"] as? String ?? "", model: model ?? ""))
            }
            let pages = (object["num_pages"] as? NSNumber)?.intValue ?? 1
            if page >= pages { break }
            page += 1
        }
        return result
    }
}
