// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: the aiohttp error handling the TTS plugins share (`resp.raise_for_status()`, `asyncio.TimeoutError`,
// `aiohttp.ClientResponseError`), and SynthesizeStream's per-run socket use. The pools, the error mapping to
// `EngineError` and the segment sessions are ours.

import CryptoKit
import Foundation
import Synchronization

/// A `ValueError` a plugin raises for an option out of range, with upstream's message.
public struct ProviderOptionError: Error, Sendable, Hashable, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ message: String) { description = message }
    public var errorDescription: String? { description }
}

/// How an aiohttp request ended when it did not give a body: the three cases the plugins tell apart.
public enum HTTPFailure: Error, Sendable {
    /// `asyncio.TimeoutError`.
    case timeout
    /// `aiohttp.ClientResponseError` from `raise_for_status()`: the status, the reason phrase as `e.message`, and
    /// the headers. The body is kept for our own messages; upstream does not read it.
    case response(status: Int, message: String, headers: [String: String], body: Data)
    /// Anything else the transport threw.
    case other(any Error)
}

public enum ProviderHTTP {
    /// Sends a request and, like `raise_for_status()`, fails for a status of 400 and above. URLSession does not
    /// give the server's reason phrase, so `e.message` is the standard phrase for the status.
    public static func send(_ request: URLRequest, transport: any HTTPTransport, raiseForStatus: Bool = true) async throws(HTTPFailure) -> (Data, HTTPURLResponse) {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError where error.code == .timedOut {
            throw .timeout
        } catch {
            throw .other(error)
        }
        if raiseForStatus && response.statusCode >= 400 {
            throw .response(status: response.statusCode, message: reason(response.statusCode),
                            headers: headers(of: response), body: data)
        }
        return (data, response)
    }

    public static func reason(_ status: Int) -> String { APIError.httpReasonPhrases[status] ?? "" }

    static func headers(of response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { result[key.lowercased()] = value }
        }
        return result
    }

    /// `async for line in resp.content`: the body cut after each `\n`, the newline kept.
    public static func lines(_ data: Data) -> [Data] {
        var result: [Data] = []
        var start = data.startIndex
        for index in data.indices where data[index] == 0x0A {
            result.append(data[start...index])
            start = data.index(after: index)
        }
        if start < data.endIndex { result.append(data[start...]) }
        return result
    }

    /// `aiohttp.ClientTimeout(total=30, sock_connect=timeout)`: URLRequest has one timeout, the total.
    public static let totalTimeout: Double = 30
}

/// Our mapping from the ported `APIError` to the errors the app shows. A refused key, a wait and a service error
/// with a status become `EngineError`; connection errors, timeouts and errors without a status stay `APIError`,
/// which `ClipBridge` passes through unchanged, so the retry loop sees upstream's `retryable`.
public enum ProviderErrors {
    public static func forEngine(_ error: any Error, retryAfter: Double? = nil) -> any Error {
        guard let api = error as? APIError, let code = api.statusCode else { return error }
        switch code {
        case 401, 403: return EngineError.unauthorized("")
        case 429: return EngineError.rateLimited(retryAfter ?? api.retryAfter)
        case ..<0: return api
        default: return EngineError.service(code, api.message)
        }
    }

    /// Runs one attempt and maps its error.
    nonisolated(nonsending) public static func mapped<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw forEngine(error)
        }
    }
}

/// Lasting sockets per service, key and settings, shared by every session of an engine so `prewarm` helps the
/// first sentence. Ours.
public final class SocketPools: Sendable {
    public static let shared = SocketPools()
    private let pools = Mutex<[String: (kind: EngineKind, pool: WebSocketPool)]>([:])

    public init() {}

    /// The pool for a service, the credentials and the settings that go into the handshake.
    public func pool(kind: EngineKind, credentials: Credentials, settings: String, transport: any WebSocketTransport,
                     options: APIConnectOptions, maxSessionDuration: Double?, markRefreshedOnGet: Bool,
                     request: @escaping @Sendable () throws -> URLRequest) -> WebSocketPool {
        let material = [kind.rawValue, credentials.key, credentials.keyID, credentials.region, credentials.address, settings]
            .joined(separator: "\u{1F}")
        let key = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        return pools.withLock { pools in
            if let existing = pools[key] { return existing.pool }
            let pool = WebSocketPool(transport: transport, options: options, maxSessionDuration: maxSessionDuration,
                                     markRefreshedOnGet: markRefreshedOnGet, request: request)
            pools[key] = (kind, pool)
            return pool
        }
    }

    private struct Other: Sendable {
        let kind: EngineKind?
        let value: any AnyObject & Sendable
        let close: (@Sendable () async -> Void)?
    }

    private let others = Mutex<[String: Other]>([:])

    /// Any other shared object (a pool of another connection type), made once per key. With a kind and a way
    /// to close it, it is closed with the other pools of that kind.
    public func shared<T: AnyObject & Sendable>(_ key: String, kind: EngineKind? = nil, close: (@Sendable (T) async -> Void)? = nil,
                                                make: () -> T) -> T {
        let hashed = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return others.withLock { (others: inout [String: Other]) -> T in
            if let existing = others[hashed]?.value as? T { return existing }
            let value = make()
            var closer: (@Sendable () async -> Void)?
            if let close { closer = { await close(value) } }
            others[hashed] = Other(kind: kind, value: value, close: closer)
            return value
        }
    }

    /// Drops the pools of one service, closing their sockets: its key was removed or changed.
    public func close(kind: EngineKind) async {
        let (sockets, closers) = takeAll { $0 == kind }
        for pool in sockets { await pool.close() }
        for close in closers { await close() }
    }

    /// Drops every pool, closing their sockets.
    public func closeAll() async {
        let (sockets, closers) = takeAll { _ in true }
        for pool in sockets { await pool.close() }
        for close in closers { await close() }
    }

    private func takeAll(_ matches: (EngineKind?) -> Bool) -> ([WebSocketPool], [@Sendable () async -> Void]) {
        let sockets = pools.withLock { pools -> [WebSocketPool] in
            let taken = pools.filter { matches($0.value.kind) }
            for key in taken.keys { pools[key] = nil }
            return taken.values.map(\.pool)
        }
        let closers = others.withLock { others -> [@Sendable () async -> Void] in
            let taken = others.filter { matches($0.value.kind) }
            for key in taken.keys { others[key] = nil }
            return taken.values.compactMap(\.close)
        }
        return (sockets, closers)
    }

    /// How many pools are kept. For tests.
    public var count: Int { pools.withLock { $0.count } + others.withLock { $0.count } }
}

/// One segment's result while it is being received.
public struct SegmentAudio: Sendable {
    public var pieces: [Data] = []
    public var words: [TimedString] = []
    public var characters: [TimedString] = []
    public var bytes: Int { pieces.reduce(0) { $0 + $1.count } }

    public init() {}

    public mutating func push(_ data: Data, progress: RetryLoop.StreamAttempt, bytesPerSecond: Double?) {
        guard !data.isEmpty else { return }
        pieces.append(data)
        // the retry loop only asks whether any audio came; for encoded audio a byte counts as some
        progress.pushed(duration: bytesPerSecond.map { Double(data.count) / $0 } ?? Double(data.count))
    }
}

public enum ProviderSessions {
    /// The tokens a sentence stream gives for a whole text: `push_text(text)` then `end_input()`.
    public static func tokens(_ tokenizer: any SentenceTokenizer, _ text: String) -> [String] {
        var stream = tokenizer.stream(language: nil)
        var out: [TokenData] = []
        do {
            out += try stream.push(text)
            out += try stream.endInput()
        } catch {
            return []
        }
        return out.map(\.token)
    }

    /// A session that speaks each pushed segment as one run of upstream's `SynthesizeStream` (the segment's text,
    /// then the end of input), inside `SynthesizeStream._main_task`'s retry loop. Ours: `maxInFlight` sentences are
    /// made at once, so the next one is ready while one plays.
    public static func segments(options: APIConnectOptions, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                                maxInFlight: Int = 3,
                                run: @escaping @Sendable (_ request: SynthesisRequest, _ progress: RetryLoop.StreamAttempt) async throws -> SpeechClip)
        -> SegmentSession {
        SegmentSession(synthesize: { request in
            let result = Mutex<SpeechClip?>(nil)
            try await RetryLoop.streamed(pushedText: { request.text }, expectedSegments: { 1 }, options: options,
                                         sleep: sleep, delay: ClipBridge.honouringRetryAfter) { _, progress in
                progress.startSegment()
                let clip = try await run(request, progress)
                result.withLock { $0 = clip }
            }
            let clip = result.withLock { $0 } ?? SpeechClip(audio: Data(), format: "wav")
            return SegmentResult(clip: clip, voice: request.voice)
        }, maxInFlight: maxInFlight)
    }

    /// The same on a pooled socket. A failed run's socket is dropped from the pool, as `pool.connection()` does
    /// on an exception; a clean one goes back.
    public static func segments(pool: WebSocketPool, options: APIConnectOptions, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                                maxInFlight: Int = 3,
                                run: @escaping @Sendable (_ socket: any WebSocketConnection, _ request: SynthesisRequest,
                                                          _ progress: RetryLoop.StreamAttempt) async throws -> SpeechClip)
        -> SegmentSession {
        segments(options: options, sleep: sleep, maxInFlight: maxInFlight) { request, progress in
            try await pooled(pool) { socket in try await run(socket, request, progress) }
        }
    }

    /// `async with pool.connection() as ws:`.
    nonisolated(nonsending) public static func pooled<T>(_ pool: WebSocketPool, _ body: (any WebSocketConnection) async throws -> T) async throws -> T {
        let socket = try await pool.get()
        do {
            let value = try await body(socket.connection)
            await pool.put(socket)
            return value
        } catch {
            await pool.remove(socket)
            throw error
        }
    }

    /// Text of a WebSocket message as aiohttp's `msg.data` for TEXT; nil for binary.
    public static func text(_ message: WebSocketMessage) -> String? {
        if case .text(let s) = message { return s }
        return nil
    }

    /// `json.loads(text)` as a dictionary, or nil when it is not a JSON object.
    public static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) as? [String: Any]
    }
}

/// The audio file type a few providers give, from the encoding names they use.
public enum ProviderClip {
    /// PCM pieces as a WAV clip, encoded pieces joined, with times placed in the text.
    public static func make(_ audio: SegmentAudio, encoding: AudioEncoding, text: String) -> SpeechClip {
        switch encoding {
        case .pcm16(let rate, let channels):
            return ClipBridge.clip(pcm: audio.pieces.reduce(into: Data()) { $0.append($1) }, sampleRate: rate,
                                   channels: channels, text: text, words: audio.words, characters: audio.characters)
        default:
            return ClipBridge.clip(encoded: audio.pieces, format: encoding.clipFormat, text: text, words: audio.words,
                                   characters: audio.characters)
        }
    }
}

/// Python behaviours the ported providers rely on.
public enum PyCompat {
    /// `base64.b64decode(text)` with `validate=False`: characters outside the alphabet are dropped first.
    public static func b64decode(_ text: String) throws -> Data {
        do {
            return try ProviderPort.b64decode(text)
        } catch {
            throw EngineError.badResponse(error.description)
        }
    }

    /// `bytes.fromhex(text)`: pairs of hex digits, spaces allowed between pairs.
    public static func fromHex(_ text: String) throws -> Data {
        var out = Data()
        var high: UInt8?
        for c in text.unicodeScalars {
            if high == nil && PyString.isSpace(c) { continue }
            guard let v = UInt8(String(c), radix: 16) else {
                throw EngineError.badResponse("non-hexadecimal number found in fromhex() arg")
            }
            if let h = high { out.append(h << 4 | v); high = nil } else { high = v }
        }
        if high != nil { throw EngineError.badResponse("non-hexadecimal number found in fromhex() arg") }
        return out
    }

    /// `repr(value)` / `str(dict)` of a value from `json.loads`.
    public static func repr(_ value: PyJSON) -> String { value.pythonRepr }

    /// `json.loads(text)` keeping key order.
    public static func loads(_ text: String) throws -> PyJSON { try PyJSON.parse(Data(text.utf8)) }

    /// `type(e).__name__: str(e)` as the plugins format a caught error. Swift's type name stands in for a
    /// Python exception class that has no counterpart here.
    public static func describe(_ error: any Error) -> String {
        if let api = error as? APIError { return "\(api.className): \(api.description)" }
        if let value = error as? ProviderOptionError { return "ValueError: \(value.description)" }
        return "\(type(of: error)): \(error.localizedDescription)"
    }
}

/// Raised when a wait runs out (`asyncio.wait_for`'s `TimeoutError`).
public struct ProviderTimeout: Error, Sendable {
    /// Runs `body`, failing with `ProviderTimeout` when `limit` passes first.
    public static func run<T: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        do {
            return try await withStreamTimeout(limit, body)
        } catch is StreamTimeout {
            throw ProviderTimeout()
        }
    }
}
