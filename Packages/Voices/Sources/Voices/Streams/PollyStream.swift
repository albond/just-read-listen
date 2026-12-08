// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-plugins/livekit-plugins-aws/livekit/plugins/aws/tts.py (and utils._strip_nones).
// The request is the REST-JSON `POST /v1/speech` that the existing engine signs with `SigV4`.

import Foundation

/// The Amazon Polly plugin: one SynthesizeSpeech request, the mp3 read as it arrives.
public enum PollyLiveKit {
    public static let defaultSpeechEngine = "generative"
    public static let defaultVoice = "Ruth"
    public static let defaultTextType = "text"
    public static let defaultSampleRate = 16000

    /// `_TTSOptions`.
    public struct Options: Sendable, Hashable {
        public var voice: String
        public var speechEngine: String
        public var region: String?
        public var sampleRate: Int
        public var language: LiveKitLanguageCode?
        public var textType: String

        public init(voice: String = defaultVoice, language: String? = nil, speechEngine: String = defaultSpeechEngine,
                    textType: String = defaultTextType, sampleRate: Int = defaultSampleRate, region: String? = nil) {
            self.voice = voice
            self.speechEngine = speechEngine
            self.textType = textType
            self.region = region?.isEmpty == false ? region : nil
            self.language = language.flatMap { $0.isEmpty ? nil : LiveKitLanguageCode($0) }
            self.sampleRate = sampleRate
        }

        /// The `model` property.
        public var model: String { speechEngine }
    }

    /// The parameters `ChunkedStream._run` passes, after `_strip_nones`, in call order.
    public static func parameters(_ opts: Options, text: String) -> [(String, PyJSON)] {
        var params: [(String, PyJSON)] = [
            ("Text", .string(text)), ("OutputFormat", "mp3"), ("Engine", .string(opts.speechEngine)), ("VoiceId", .string(opts.voice)),
            ("TextType", .string(opts.textType)), ("SampleRate", .string(String(opts.sampleRate))),
        ]
        if let language = opts.language { params.append(("LanguageCode", .string(language.code))) }
        return params
    }

    /// The members of `SynthesizeSpeechInput` in the order botocore serializes them.
    static let memberOrder = ["Engine", "LanguageCode", "LexiconNames", "OutputFormat", "SampleRate", "SpeechMarkTypes", "Text",
                              "TextType", "VoiceId"]

    /// The JSON body botocore writes for the parameters.
    public static func body(_ params: [(String, PyJSON)]) -> PyJSON {
        .object(memberOrder.compactMap { name in params.first { $0.0 == name } })
    }

    /// The signed request.
    public static func request(_ opts: Options, text: String, accessKeyID: String, secretKey: String,
                               date: Date = Date()) throws -> URLRequest {
        let region = opts.region ?? "us-east-1"
        guard let url = URL(string: "https://polly.\(region).amazonaws.com/v1/speech") else { throw APIError.connection("Invalid URL.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body(parameters(opts, text: text)).data(.python)
        // AioConfig(read_timeout=10)
        request.timeoutInterval = 10
        return SigV4(accessKeyID: accessKeyID, secretKey: secretKey, region: region, service: "polly").signed(request, date: date)
    }

    /// `ChunkedStream._run`: a connect timeout is `APITimeoutError`; anything else is `APIConnectionError`.
    public static func run(_ opts: Options, text: String, accessKeyID: String, secretKey: String, http: any HTTPStreamTransport,
                           output: SegmentOutput, date: Date = Date()) async throws {
        let request = try request(opts, text: text, accessKeyID: accessKeyID, secretKey: secretKey, date: date)
        do {
            let (pieces, response) = try await http.stream(request)
            guard (200..<300).contains(response.statusCode) else {
                // botocore raises a ClientError, which the plugin's `except Exception` turns into a connection error
                let body = String(decoding: try await collect(pieces), as: UTF8.self)
                throw ClientError(status: response.statusCode, body: body,
                                  retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds))
            }
            for try await piece in pieces { output.push(piece) }
        } catch let error as URLError where error.code == .timedOut {
            throw APIError.timeout()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.connection(cause: error)
        }
    }

    /// botocore's `ClientError`: the service's answer to a request it refused.
    public struct ClientError: Error, Sendable, Hashable {
        public var status: Int
        public var body: String
        public var retryAfter: Double?
    }
}

// MARK: Our engine

/// Amazon Polly as a streaming engine: each sentence is one request whose mp3 is handed on as it arrives. Our
/// layer over the exact port: the app's voice, engine family and language; Polly's own throttling and refused
/// keys read as status errors (upstream retries every failure as a connection error); and, for voices that
/// report them, word times from a speech-marks request made at the same time, as the HTTP engine does.
public struct PollyStreamingEngine: StreamingEngine {
    public let http: any HTTPStreamTransport
    public let marks: any HTTPTransport
    public let lookup: SegmentSession.Lookup?
    public let store: SegmentSession.Store?
    public let sleep: RetryLoop.Sleep
    public let clock: @Sendable () -> Date

    public init(http: any HTTPStreamTransport = URLSessionStreamTransport(), marks: any HTTPTransport = URLSessionTransport(),
                lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.http = http
        self.marks = marks
        self.lookup = lookup
        self.store = store
        self.sleep = sleep
        self.clock = clock
    }

    public var kind: EngineKind { .polly }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: voice.timings && voice.model != "generative")
    }

    /// The app's choices: the voice's engine family (neural by default), 24 kHz mp3 as the HTTP engine asks.
    public static func options(for request: SynthesisRequest, credentials: Credentials) throws -> PollyLiveKit.Options {
        let region = try PollyEngine.region(credentials)
        return PollyLiveKit.Options(voice: request.voice.voiceID, language: PollyEngine.languageCode(for: request),
                                    speechEngine: request.voice.model.isEmpty ? "neural" : request.voice.model,
                                    sampleRate: 24000, region: region)
    }

    static func keys(_ credentials: Credentials) throws -> (String, String) {
        let keyID = credentials.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyID.isEmpty, !secret.isEmpty else { throw EngineError.notConfigured }
        return (keyID, secret)
    }

    /// Polly's refusals as status errors: a throttle is retried, a refused key or a bad request is not.
    static func mapped(_ error: any Error) -> any Error {
        guard let api = error as? APIError, let client = api.cause as? PollyLiveKit.ClientError else { return error }
        let throttled = client.status == 429 || client.body.contains("Throttling") || client.body.contains("TooManyRequests")
        var status = APIError.status(HTTPTransportMessage.text(client.body), statusCode: throttled ? 429 : client.status,
                                     body: client.body)
        status.retryAfter = client.retryAfter
        return status
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options: APIConnectOptions) async throws -> any SpeechSession {
        let (keyID, secret) = try Self.keys(credentials)
        let stream = self.http, marks = self.marks, clock = self.clock
        let engine = PollyEngine(clock: clock)
        return StreamedSegmentSession(
            options: options, maxInFlight: 2, sleep: sleep, lookup: lookup, store: store,
            makeOutput: { segment, progress, emit in
                SegmentOutput(segmentID: segment.id, encoding: .mp3, progress: progress, emit: emit)
            },
            run: { segment, _, output in
                let opts = try Self.options(for: segment.request, credentials: credentials)
                let wantsMarks = segment.request.voice.timings && opts.speechEngine != "generative"
                let timings: Task<[WordTiming], Never>? = wantsMarks ? Task {
                    guard let request = try? engine.makeRequest(path: "/v1/speech", query: [], body: [
                        "Text": segment.text, "TextType": "text", "VoiceId": opts.voice, "Engine": opts.speechEngine,
                        "OutputFormat": "json", "SpeechMarkTypes": ["word"],
                    ].merging(opts.language.map { ["LanguageCode": $0.code] } ?? [:]) { a, _ in a }, credentials: credentials),
                          let (data, _) = try? await PollyEngine.send(request, transport: marks) else { return [] }
                    return PollyEngine.timings(fromMarks: data, text: segment.text)
                } : nil
                output.startSegment(segmentID: segment.id)
                do {
                    try await PollyLiveKit.run(opts, text: segment.text, accessKeyID: keyID, secretKey: secret, http: stream,
                                               output: output, date: clock())
                } catch {
                    timings?.cancel()
                    throw Self.mapped(error)
                }
                if let timings {
                    let text = segment.text as NSString
                    let words = await timings.value.map {
                        TimedString(text: text.substring(with: NSRange(location: $0.offset, length: $0.length)), startTime: $0.start, endTime: $0.end)
                    }
                    output.pushTimedTranscript(words)
                }
            })
    }
}

/// The message in an error body, read as the HTTP engines read it.
enum HTTPTransportMessage {
    static func text(_ body: String) -> String { URLSessionTransport.message(in: Data(body.utf8)) }
}
