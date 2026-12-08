import Foundation
import Synchronization

/// What a streaming engine can do with a voice. `TTSCapabilities` upstream.
public struct StreamCapabilities: Sendable, Hashable {
    /// Text can be sent while audio comes back, over one lasting connection.
    public var streaming: Bool
    /// The audio comes with times for its words or characters.
    public var alignedTranscript: Bool

    public init(streaming: Bool, alignedTranscript: Bool) {
        self.streaming = streaming
        self.alignedTranscript = alignedTranscript
    }
}

/// The form of audio pieces a session gives out.
public enum AudioEncoding: Sendable, Hashable {
    /// Raw 16-bit little-endian samples.
    case pcm16(sampleRate: Int, channels: Int)
    case mp3
    case wav
    case opus
    case aac
    case flac

    /// The file type a whole clip of this audio has once gathered, as `SpeechClip.format` names it.
    public var clipFormat: String {
        switch self {
        case .pcm16, .wav: "wav"
        case .mp3: "mp3"
        case .opus: "opus"
        case .aac: "aac"
        case .flac: "flac"
        }
    }
}

/// One piece of the book to say: usually a sentence, with the request it would be as a whole clip.
public struct TextSegment: Sendable, Hashable, Identifiable {
    public var id: String
    public var text: String
    /// The request this segment is: the text, voice, language and pitch. Also the cache key's source.
    public var request: SynthesisRequest

    public init(id: String = LiveKitTokenizer.shortUUID(), request: SynthesisRequest) {
        self.id = id
        self.text = request.text
        self.request = request
    }
}

/// What a session gives out, segment by segment and in order.
public enum SpeechEvent: Sendable {
    /// The service began on a segment.
    case started(segmentID: String)
    /// A piece of audio of a segment.
    case audio(segmentID: String, Data, AudioEncoding)
    /// Words or characters with times in seconds from the segment's start.
    case words(segmentID: String, [TimedString])
    /// A fallback answered with another voice than the segment's. The cache key uses this voice.
    case spokenBy(segmentID: String, VoiceInfo)
    /// The whole segment, ready for a player and for `AudioCache`; its timings are in the segment's text.
    case finished(segmentID: String, SpeechClip)
}

/// One lasting conversation with a speech service: segments go in, events come out.
public protocol SpeechSession: Sendable {
    /// Every event, in order. It ends after `endInput()` once the last segment is finished, or with the error
    /// that ended the session.
    var events: AsyncThrowingStream<SpeechEvent, Error> { get }
    /// A whole sentence from the book.
    func push(_ segment: TextSegment) async throws
    /// Asks the service to say what it has, without waiting for more text.
    func flush() async throws
    /// No more segments will come.
    func endInput() async throws
    /// Stops at once; what is in flight is dropped.
    func close() async
    /// Drops a segment that has not begun yet, so later segments do not wait for it; true when it was dropped.
    /// A segment already begun goes on. Not upstream.
    func cancel(segmentID: String) async -> Bool
}

public extension SpeechSession {
    func cancel(segmentID: String) async -> Bool { false }
}

/// An engine that keeps a connection open and speaks segment after segment.
public protocol StreamingEngine: Sendable {
    var kind: EngineKind { get }
    func capabilities(for voice: VoiceInfo) -> StreamCapabilities
    func open(voice: VoiceInfo, language: String, credentials: Credentials,
              http: any HTTPTransport, ws: any WebSocketTransport,
              options: APIConnectOptions) async throws -> any SpeechSession
    /// Opens a connection ahead of time, so the first sentence does not wait for the handshake.
    func prewarm(credentials: Credentials, ws: any WebSocketTransport) async
    /// The same for the voice and language about to read, for an engine whose connection is fixed to them.
    func prewarm(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) async
    /// Closes the connections and clients kept for this service, as when its key is removed or changed. Ours.
    func forget() async
}

public extension StreamingEngine {
    func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {}
    func prewarm(voice: VoiceInfo, language: String, credentials: Credentials, ws: any WebSocketTransport) async {
        await prewarm(credentials: credentials, ws: ws)
    }
    func forget() async {}
}

/// Sends a request and gives the answer's bytes as they arrive: for chunked HTTP and server-sent events.
public protocol HTTPStreamTransport: Sendable {
    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
}

public struct URLSessionStreamTransport: HTTPStreamTransport {
    public let session: URLSession
    /// The size of the pieces given out; bytes are gathered until a piece is full or the answer ends.
    public let chunkSize: Int

    public init(session: URLSession = .shared, chunkSize: Int = 4096) {
        self.session = session
        self.chunkSize = chunkSize
    }

    public func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let (stream, streamContinuation) = AsyncThrowingStream.makeStream(of: Data.self)
        streamContinuation.onTermination = { _ in task.cancel() }
        let delegate = StreamDelegate(stream: stream, streamContinuation: streamContinuation)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.begin(continuation, task: task)
            }
        } onCancel: {
            task.cancel()
            delegate.cancelHandshake()
        }
    }

    private final class StreamDelegate: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var handshake: CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>?
            var handshakeOutcome: Result<HTTPURLResponse, Error>?
            var streamFinished = false
        }

        private let state = Mutex(State())
        private let stream: AsyncThrowingStream<Data, Error>
        private let streamContinuation: AsyncThrowingStream<Data, Error>.Continuation

        init(stream: AsyncThrowingStream<Data, Error>,
             streamContinuation: AsyncThrowingStream<Data, Error>.Continuation) {
            self.stream = stream
            self.streamContinuation = streamContinuation
        }

        func begin(_ continuation: CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>,
                   task: URLSessionDataTask) {
            let immediate = state.withLock { s -> Result<HTTPURLResponse, Error>? in
                if let outcome = s.handshakeOutcome { return outcome }
                s.handshake = continuation
                return nil
            }
            if let immediate {
                switch immediate {
                case .success(let http):
                    continuation.resume(returning: (stream, http))
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            } else {
                task.resume()
            }
        }

        func cancelHandshake() {
            let (handshake, finishStream) = state.withLock {
                s -> (CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>?, Bool) in
                guard s.handshakeOutcome == nil else { return (nil, false) }
                s.handshakeOutcome = .failure(CancellationError())
                let h = s.handshake
                s.handshake = nil
                let finish = !s.streamFinished
                s.streamFinished = true
                return (h, finish)
            }
            if finishStream { streamContinuation.finish(throwing: CancellationError()) }
            handshake?.resume(throwing: CancellationError())
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                let err = EngineError.badResponse("Not an HTTP answer.")
                let (handshake, finishStream) = state.withLock {
                    s -> (CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>?, Bool) in
                    guard s.handshakeOutcome == nil else { return (nil, false) }
                    s.handshakeOutcome = .failure(err)
                    let h = s.handshake
                    s.handshake = nil
                    let finish = !s.streamFinished
                    s.streamFinished = true
                    return (h, finish)
                }
                completionHandler(.cancel)
                if finishStream { streamContinuation.finish(throwing: err) }
                handshake?.resume(throwing: err)
                return
            }
            let handshake = state.withLock {
                s -> CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>? in
                guard s.handshakeOutcome == nil else { return nil }
                s.handshakeOutcome = .success(http)
                defer { s.handshake = nil }
                return s.handshake
            }
            completionHandler(.allow)
            handshake?.resume(returning: (stream, http))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            if state.withLock({ !$0.streamFinished }) {
                streamContinuation.yield(data)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (handshake, failure, shouldFinishStream) = state.withLock {
                s -> (CheckedContinuation<(AsyncThrowingStream<Data, Error>, HTTPURLResponse), Error>?, (any Error)?, Bool) in
                let finish = !s.streamFinished
                s.streamFinished = true
                if s.handshakeOutcome == nil {
                    let err: any Error = error ?? EngineError.badResponse("Not an HTTP answer.")
                    s.handshakeOutcome = .failure(err)
                    let h = s.handshake
                    s.handshake = nil
                    return (h, err, finish)
                }
                return (nil, error, finish)
            }
            if shouldFinishStream {
                if let failure {
                    streamContinuation.finish(throwing: failure)
                } else {
                    streamContinuation.finish()
                }
            }
            if let handshake, let failure {
                handshake.resume(throwing: failure)
            }
        }
    }
}

/// Lines of a server-sent event stream: the `data:` payloads, one per event.
public struct ServerSentEvents: Sendable {
    private var pending = Data()
    private var data: [String] = []

    public init() {}

    /// Takes the next bytes and returns the events they complete.
    public mutating func push(_ bytes: Data) -> [String] {
        pending.append(bytes)
        var events: [String] = []
        var cursor = pending.startIndex
        while let newline = pending[cursor...].firstIndex(of: 0x0A) {
            var line = pending[cursor..<newline]
            cursor = pending.index(after: newline)
            if line.last == 0x0D { line = line.dropLast() }
            let text = String(decoding: line, as: UTF8.self)
            if text.isEmpty {
                if !data.isEmpty { events.append(data.joined(separator: "\n")) }
                data = []
            } else if text.hasPrefix("data:") {
                var value = text.dropFirst(5)
                if value.hasPrefix(" ") { value = value.dropFirst() }
                data.append(String(value))
            }
        }
        if cursor == pending.endIndex {
            pending.removeAll(keepingCapacity: true)
        } else if cursor > pending.startIndex {
            pending = Data(pending[cursor...])
        }
        return events
    }

    /// The last event when the stream ended without a blank line.
    public mutating func finish() -> [String] {
        var events = push(Data("\n".utf8))
        if !data.isEmpty { events.append(data.joined(separator: "\n")); data = [] }
        return events
    }
}
