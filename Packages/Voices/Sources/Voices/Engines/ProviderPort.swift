// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: the shared error handling of the TTS plugins (aiohttp `raise_for_status`, the `except` chains of
// `ChunkedStream._run`), and the Python behaviours they rely on (`str.splitlines`, `base64.b64decode`,
// `repr` of a dict). The bridge to `EngineError`, Retry-After and the client identity switch are ours.

import Foundation
import Synchronization

/// Helpers shared by the ported OpenAI, Groq, xAI, Rime, Hume and LMNT engines.
public enum ProviderPort {
    /// The headers some plugins send to name LiveKit's SDK as the client (Hume's `X-Hume-Client-Name: livekit`
    /// and `X-Hume-Client-Version`). They are sent as upstream sends them until the user decides otherwise;
    /// when false, they are left out. SDK telemetry headers (`X-Stainless-*`, the SDKs' `User-Agent`) are never
    /// sent: they name a client library this app does not use.
    public static let sendsUpstreamClientHeaders = true

    // MARK: aiohttp

    /// `resp.content_type`: the media type of `Content-Type`, lowercased; `application/octet-stream` when absent.
    public static func contentType(_ response: HTTPURLResponse) -> String {
        guard let header = response.value(forHTTPHeaderField: "Content-Type"), !header.isEmpty else {
            return "application/octet-stream"
        }
        return PyString.strip(String(header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0])).lowercased()
    }

    /// `aiohttp.ClientResponseError` from `raise_for_status()`: the status and the reason phrase. aiohttp uses
    /// the server's reason phrase; `HTTPURLResponse` does not keep it, so Python's standard phrase is used.
    public struct ResponseError: Error, Sendable {
        public var status: Int
        public var message: String
        /// Ours: what the answer said, for the user.
        public var engineError: EngineError
        /// Ours: the service's `Retry-After`.
        public var retryAfter: Double?
    }

    /// `resp.raise_for_status()`.
    public static func raiseForStatus(_ data: Data, _ response: HTTPURLResponse) throws(ResponseError) {
        guard response.statusCode >= 400 else { return }
        throw ResponseError(status: response.statusCode, message: reason(response.statusCode),
                            engineError: engineError(data, response), retryAfter: retryAfter(response))
    }

    public static func reason(_ status: Int) -> String {
        APIError.httpReasonPhrases[status] ?? ""
    }

    // MARK: Our bridge to EngineError

    /// What a failed answer means for the user, as `HTTPTransport.checked` reads it. Kept as the `cause` of the
    /// ported `APIError`, so the app can say "the key was not accepted" without changing the retry rules.
    public static func engineError(_ data: Data, _ response: HTTPURLResponse) -> EngineError {
        do {
            _ = try URLSessionTransport.checkStatus(data: data, response: response)
            return .service(response.statusCode, URLSessionTransport.message(in: data))
        } catch let error as EngineError {
            return error
        } catch {
            return .service(response.statusCode, URLSessionTransport.message(in: data))
        }
    }

    /// What a refused WebSocket upgrade means for the user, from its status alone.
    public static func engineError(status: Int) -> EngineError {
        switch status {
        case 401, 403: .unauthorized("")
        case 429: .rateLimited(nil)
        default: .service(status, "")
        }
    }

    /// A WebSocket handshake the server refused, as `aiohttp.WSServerHandshakeError` (a `ClientResponseError`)
    /// would carry it: the status and its reason phrase. Nil for any other failure.
    public static func handshakeFailure(_ error: any Error) -> ResponseError? {
        guard let api = error as? APIError, case .status(let code, _) = api.kind, code > 0 else { return nil }
        return ResponseError(status: code, message: reason(code), engineError: engineError(status: code), retryAfter: nil)
    }

    public static func retryAfter(_ response: HTTPURLResponse) -> Double? {
        response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds)
    }

    /// The `EngineError` an error carries somewhere in its cause chain, for messages in the app.
    public static func engineError(in error: any Error) -> EngineError? {
        var current: (any Error)? = error
        for _ in 0..<10 {
            guard let e = current else { return nil }
            if let engine = e as? EngineError { return engine }
            if let response = e as? ResponseError { return response.engineError }
            current = (e as? APIError)?.cause
        }
        return nil
    }

    /// `APIStatusError(...)` from a failed answer, with our cause and Retry-After attached.
    public static func statusError(_ message: String, _ failure: ResponseError, requestID: String? = nil, body: String? = nil) -> APIError {
        var error = APIError.status(message, statusCode: failure.status, requestID: requestID, body: body, cause: failure.engineError)
        error.retryAfter = failure.retryAfter
        return error
    }

    /// `create_api_error_from_http(e.message, status=e.status)`, with our cause attached.
    public static func httpError(_ failure: ResponseError) -> APIError {
        var error = APIError.fromHTTP(failure.message, status: failure.status)
        error.cause = failure.engineError
        error.retryAfter = failure.retryAfter
        return error
    }

    /// True for what upstream catches as `asyncio.TimeoutError`: a request or socket that timed out.
    public static func isTimeout(_ error: any Error) -> Bool {
        if error is StreamTimeout || error is ProviderTimeout { return true }
        if let url = error as? URLError { return url.code == .timedOut }
        if let api = error as? APIError, case .timeout = api.kind { return true }
        return false
    }

    /// Cancellation is never turned into a service error: it ends the work at once, as upstream's
    /// `CancelledError` (a `BaseException`) passes every `except Exception`.
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }

    // MARK: Python

    /// `str.splitlines()`: breaks at `\n`, `\r`, `\r\n`, `\v`, `\f`, `\x1c`-`\x1e`, `\x85`, U+2028 and U+2029,
    /// and drops the breaks. httpx's `iter_lines` gives the same lines for a whole body.
    public static func splitlines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        var previousCR = false
        for c in text.unicodeScalars {
            if previousCR {
                previousCR = false
                if c == "\n" { continue }
            }
            switch c.value {
            case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
                lines.append(String(current))
                current = String.UnicodeScalarView()
            case 0x0D:
                lines.append(String(current))
                current = String.UnicodeScalarView()
                previousCR = true
            default:
                current.append(c)
            }
        }
        if !current.isEmpty { lines.append(String(current)) }
        return lines
    }

    public struct Base64Failure: Error, Sendable, CustomStringConvertible {
        public var description: String { "Incorrect padding" }
    }

    /// `base64.b64decode(s)` (not validating): characters outside the alphabet are dropped first, then the
    /// padding must be right.
    public static func b64decode(_ text: String) throws(Base64Failure) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var firstPadIndex: Int?
        for b in text.utf8 {
            let isAlphabet = (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || (b >= 0x30 && b <= 0x39)
                || b == 0x2B || b == 0x2F || b == 0x3D
            if isAlphabet {
                if b == 0x3D, firstPadIndex == nil { firstPadIndex = bytes.count }
                bytes.append(b)
            }
        }
        // Python stops at the first complete padded quantum; trailing "=" beyond it are ignored
        if let pad = firstPadIndex {
            let needed = (4 - pad % 4) % 4
            var padCount = 0
            var i = pad
            while i < bytes.count, bytes[i] == 0x3D {
                padCount += 1
                i += 1
            }
            guard needed > 0, padCount >= needed else { throw Base64Failure() }
            bytes.removeSubrange((pad + needed)..<bytes.count)
        } else if bytes.count % 4 != 0 {
            throw Base64Failure()
        }
        guard let data = Data(base64Encoded: Data(bytes)) else { throw Base64Failure() }
        return data
    }

    /// `repr(value)` / `str(dict)` of a value that came from `json.loads`.
    public static func pyRepr(_ value: PyJSON) -> String { value.pythonRepr }

    /// `json.loads(text)`.
    public static func jsonLoads(_ text: String) throws -> PyJSON {
        try PyJSON.parse(Data(text.utf8))
    }

    // MARK: Clips (ours)

    /// Gathered audio as a clip a player opens. `mimeType` is what upstream hands its decoder.
    public static func clip(audio: Data, mimeType: String, sampleRate: Int, text: String) -> SpeechClip {
        switch mimeType {
        case "audio/pcm", "application/octet-stream":
            return ClipBridge.clip(pcm: audio, sampleRate: sampleRate, text: text)
        default:
            return ClipBridge.clip(encoded: [audio], format: clipFormat(mimeType), text: text)
        }
    }

    /// The `SpeechClip.format` of a media type.
    public static func clipFormat(_ mimeType: String) -> String {
        switch mimeType {
        case "audio/mpeg", "audio/mp3", "audio/x-mpeg": "mp3"
        case "audio/aac", "audio/x-aac": "aac"
        case "audio/flac", "audio/x-flac": "flac"
        case "audio/wav", "audio/wave", "audio/x-wav": "wav"
        case "audio/opus", "audio/ogg", "audio/webm": "opus"
        case "audio/mp4": "m4a"
        default: "wav"
        }
    }

    /// The failure the retry loop raises for text that gave no audio. Raised by the engine itself, so a caller
    /// that does not use the retry loop never gets an empty clip.
    public static func noAudio(_ text: String) -> APIError {
        APIError("no audio frames were pushed for text: \(text)")
    }

    /// The key, trimmed; a missing key is `notConfigured`, as upstream's `ValueError` at construction.
    public static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    /// A base address from the credentials, or the default, without a trailing slash.
    public static func baseURL(_ credentials: Credentials, default fallback: String) -> String {
        var base = credentials.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = fallback }
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }
}

/// One pooled WebSocket of a provider engine.
public final class PooledSocket: Sendable {
    public let connection: any WebSocketConnection
    public init(_ connection: any WebSocketConnection) { self.connection = connection }
}

/// The pools of one engine value, by address and key, so sessions and prewarm share sockets the way upstream's
/// TTS object shares its `ConnectionPool`. Ours: upstream has one pool per TTS object.
public final class ProviderPools: Sendable {
    private let pools = Mutex<[String: ConnectionPool<PooledSocket>]>([:])

    public init() {}

    /// The pool for `key` (address and key hash), made on first use.
    public func pool(_ key: String, make: () -> ConnectionPool<PooledSocket>) -> ConnectionPool<PooledSocket> {
        pools.withLock { pools in
            if let pool = pools[key] { return pool }
            let pool = make()
            pools[key] = pool
            return pool
        }
    }

    /// Every pool made for a key hash.
    public func pools(matching suffix: String) -> [ConnectionPool<PooledSocket>] {
        pools.withLock { $0.filter { $0.key.hasSuffix(suffix) }.map(\.value) }
    }

    public func closeAll() async {
        let all = pools.withLock { pools -> [ConnectionPool<PooledSocket>] in
            defer { pools.removeAll() }
            return Array(pools.values)
        }
        for pool in all { await pool.close() }
    }

    /// A short stable hash of a key, so pools are told apart without keeping the key in a dictionary key.
    public static func hash(_ key: String) -> String {
        "#" + StreamClients.fingerprint(key)
    }
}

/// Our session for the WebSocket engines: each segment is one upstream `SynthesizeStream` (push the text, end
/// the input) with `SynthesizeStream._main_task`'s retry loop, over a pooled socket. Up to `maxInFlight` segments
/// are made at once, their events in push order. Audio is given out as it arrives; words when the segment is done.
public final class ProviderStreamSession: SpeechSession, Sendable {
    /// One try of one segment: sends it, gives audio pieces to `audio` as they arrive, and returns the words.
    public typealias Attempt = @Sendable (_ segment: TextSegment, _ audio: @escaping @Sendable (Data) -> Void) async throws -> [TimedString]

    private let session: StreamedSegmentSession

    public init(sampleRate: Int, options: APIConnectOptions, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                maxInFlight: Int = 1, attempt: @escaping Attempt) {
        session = StreamedSegmentSession(maxInFlight: maxInFlight) { segment, emit in
            try Task.checkCancellation()
            try await Self.run(segment, sampleRate: sampleRate, options: options, sleep: sleep, attempt: attempt, emit: emit)
        }
    }

    public var events: AsyncThrowingStream<SpeechEvent, Error> { session.events }

    private static func run(_ segment: TextSegment, sampleRate: Int, options: APIConnectOptions, sleep: @escaping RetryLoop.Sleep,
                            attempt: Attempt, emit: @escaping @Sendable (SpeechEvent) -> Void) async throws {
        emit(.started(segmentID: segment.id))
        // ours, as SegmentSession: a blank segment is not sent
        guard !PyString.strip(segment.text).isEmpty else {
            emit(.finished(segmentID: segment.id, SpeechClip(audio: Data(), format: "wav")))
            return
        }
        let gathered = LockedValue(Data())
        let words = LockedValue<[TimedString]>([])
        let encoding = AudioEncoding.pcm16(sampleRate: sampleRate, channels: 1)
        try await RetryLoop.streamed(pushedText: { segment.text }, expectedSegments: { 1 }, options: options, sleep: sleep,
                                     delay: ClipBridge.honouringRetryAfter) { _, progress in
            progress.startSegment()
            gathered.withLock { $0 = Data() }
            let found = try await attempt(segment) { piece in
                gathered.withLock { $0.append(piece) }
                progress.pushed(duration: Double(piece.count) / Double(2 * sampleRate))
                emit(.audio(segmentID: segment.id, piece, encoding))
            }
            words.withLock { $0 = found }
        }
        let timed = words.withLock { $0 }
        if !timed.isEmpty { emit(.words(segmentID: segment.id, timed)) }
        let clip = ClipBridge.clip(pcm: gathered.withLock { $0 }, sampleRate: sampleRate, text: segment.text, words: timed)
        emit(.finished(segmentID: segment.id, clip))
    }

    public func push(_ segment: TextSegment) async throws { try await session.push(segment) }

    /// Each segment is sent whole and flushed at its end, so there is nothing held back.
    public func flush() async throws { try await session.flush() }

    public func endInput() async throws { try await session.endInput() }

    public func cancel(segmentID: String) async -> Bool { await session.cancel(segmentID: segmentID) }

    public func close() async { await session.close() }
}

extension ProviderPort {
    /// Receives the next message, or throws `APITimeoutError` after `timeout` seconds: `ws.receive(timeout=)`.
    public static func receive(_ connection: any WebSocketConnection, timeout: Double?) async throws -> WebSocketMessage {
        guard let timeout else { return try await connection.receive() }
        do {
            return try await connection.receive(timeout: timeout)
        } catch is StreamTimeout {
            throw APIError.timeout()
        }
    }
}
