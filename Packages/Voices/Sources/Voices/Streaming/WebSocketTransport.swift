import Foundation
import Synchronization

/// One message on a WebSocket.
public enum WebSocketMessage: Sendable, Hashable {
    case text(String)
    case data(Data)

    /// The message's bytes: UTF-8 for text.
    public var bytes: Data {
        switch self {
        case .text(let s): Data(s.utf8)
        case .data(let d): d
        }
    }
}

/// Opens WebSockets. `URLSessionWebSocketTransport` in the app; a stub that records frames in tests.
public protocol WebSocketTransport: Sendable {
    func connect(_ request: URLRequest) async throws -> any WebSocketConnection
}

/// An open WebSocket. Sends wait until the message is handed to the network, so a fast producer waits for a
/// slow connection; receives are pulled one at a time, so nothing piles up unread.
public protocol WebSocketConnection: AnyObject, Sendable {
    func send(text: String) async throws
    func send(data: Data) async throws
    func receive() async throws -> WebSocketMessage
    func close(code: Int, reason: Data?) async
}

public extension WebSocketConnection {
    /// The normal close (1000).
    func close() async { await close(code: 1000, reason: nil) }

    /// Sends a JSON value as Python's `ws.send_json` / `send_str(json.dumps(...))` writes it.
    func send(json: PyJSON, style: PyJSON.Style = .python) async throws {
        try await send(text: json.encoded(style))
    }

    /// Messages as they are asked for: the next one is read only when the consumer wants it. The stream ends
    /// when the connection closes normally and throws when it fails.
    func messages() -> AsyncThrowingStream<WebSocketMessage, Error> {
        AsyncThrowingStream(unfolding: { [self] in
            do {
                return try await self.receive()
            } catch let error as WebSocketClosed where error.isNormal {
                return nil
            }
        })
    }
}

/// The socket was closed by the other side or by us.
public struct WebSocketClosed: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: Int
    public var reason: String

    public init(code: Int, reason: String = "") {
        self.code = code
        self.reason = reason
    }

    /// 1000 (normal) or 1001 (going away).
    public var isNormal: Bool { code == 1000 || code == 1001 }
    public var description: String { "WebSocket closed (\(code))" + (reason.isEmpty ? "" : ": \(reason)") }
}

/// WebSockets through `URLSessionWebSocketTask`. `connect` returns once the handshake is done and throws an `APIError`
/// on failure; the request's `timeoutInterval` bounds the handshake.
public struct URLSessionWebSocketTransport: WebSocketTransport {
    public let session: URLSession
    /// The largest message accepted, in bytes.
    public let maximumMessageSize: Int
    /// How long an open socket may be quiet before URLSession drops it.
    public static let idleTimeout: TimeInterval = 3600

    public init(session: URLSession = .shared, maximumMessageSize: Int = 16 * 1024 * 1024) {
        self.session = session
        self.maximumMessageSize = maximumMessageSize
    }

    public func connect(_ request: URLRequest) async throws -> any WebSocketConnection {
        let handshake = request.timeoutInterval
        var request = request
        request.timeoutInterval = Self.idleTimeout
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        let waiter = OpenWaiter()
        task.delegate = waiter
        let timer = Task {
            try? await Task.sleep(for: .seconds(max(0, handshake)))
            guard !Task.isCancelled else { return }
            waiter.finish(.failure(APIError.timeout()))
            task.cancel()
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiter.set(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
            waiter.finish(.failure(CancellationError()))
        }
        return URLSessionWebSocketConnection(task: task)
    }

    /// Waits for the handshake: resumes on open, or with the error the task ended with. The first result counts.
    private final class OpenWaiter: NSObject, URLSessionWebSocketDelegate, Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, Error>?
            var result: Result<Void, Error>?
        }

        private let state = Mutex(State())

        func set(_ c: CheckedContinuation<Void, Error>) {
            let result = state.withLock { s -> Result<Void, Error>? in
                if let result = s.result { return result }
                s.continuation = c
                return nil
            }
            if let result { c.resume(with: result) }
        }

        func finish(_ result: Result<Void, Error>) {
            let c = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard s.result == nil else { return nil }
                s.result = result
                defer { s.continuation = nil }
                return s.continuation
            }
            c?.resume(with: result)
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
            finish(.success(()))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let http = task.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode), http.statusCode != 101 {
                finish(.failure(APIError.fromHTTP(status: http.statusCode, requestID: http.value(forHTTPHeaderField: "x-request-id"),
                                                  cause: error)))
            } else if let urlError = error as? URLError {
                finish(.failure(ClipBridge.apiError(urlError)))
            } else {
                finish(.failure(APIError.connection(cause: error)))
            }
        }
    }
}

extension APIError {
    static func fromHTTP(_ message: String = "", status: Int, requestID: String?, cause: (any Error)?) -> APIError {
        var error = fromHTTP(message, status: status, requestID: requestID)
        error.cause = cause
        return error
    }
}

/// An open `URLSessionWebSocketTask`.
///
/// A receive that is cancelled (a timed receive whose time is up, for example) leaves the socket open, as
/// aiohttp's `receive(timeout=)` does: the read it started goes on, and the message it brings is the next one
/// given out. Only `close` ends the socket.
public final class URLSessionWebSocketConnection: WebSocketConnection {
    public let task: URLSessionWebSocketTask

    private struct Reading {
        /// The one read under way on the task.
        var running: Task<Void, Never>?
        /// What a finished read brought that nobody has taken yet.
        var ready: Result<URLSessionWebSocketTask.Message, Error>?
        var waiters: [(id: UInt64, continuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>)] = []
        var nextID: UInt64 = 0
        var pending: Set<UInt64> = []
    }

    private let reading = Mutex(Reading())

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    var trackedWaitersCount: Int { reading.withLock { $0.pending.count + $0.waiters.count } }

    public func send(text: String) async throws {
        do { try await task.send(.string(text)) } catch { throw mapped(error) }
    }

    public func send(data: Data) async throws {
        do { try await task.send(.data(data)) } catch { throw mapped(error) }
    }

    public func receive() async throws -> WebSocketMessage {
        let id = reading.withLock { r -> UInt64 in
            r.nextID += 1
            r.pending.insert(r.nextID)
            return r.nextID
        }
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>) in
                    let now = reading.withLock { r -> Result<URLSessionWebSocketTask.Message, Error>? in
                        guard r.pending.remove(id) != nil else { return .failure(CancellationError()) }
                        if let ready = r.ready {
                            r.ready = nil
                            return ready
                        }
                        r.waiters.append((id, continuation))
                        if r.running == nil { r.running = startRead() }
                        return nil
                    }
                    if let now { continuation.resume(with: now) }
                }
            } onCancel: {
                let waiter = reading.withLock { r -> CheckedContinuation<URLSessionWebSocketTask.Message, Error>? in
                    if r.pending.remove(id) != nil { return nil }
                    guard let index = r.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return r.waiters.remove(at: index).continuation
                }
                waiter?.resume(throwing: CancellationError())
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw mapped(error)
        }
        switch message {
        case .string(let s): return .text(s)
        case .data(let d): return .data(d)
        @unknown default: throw APIError.connection("Unknown WebSocket message.")
        }
    }

    /// Reads the next message off the task and hands it to the one waiting, or keeps it for the next receive.
    private func startRead() -> Task<Void, Never> {
        let task = self.task
        return Task { [weak self] in
            let result: Result<URLSessionWebSocketTask.Message, Error>
            do {
                result = .success(try await task.receive())
            } catch {
                result = .failure(error)
            }
            guard let self else { return }
            let waiter = self.reading.withLock { r -> CheckedContinuation<URLSessionWebSocketTask.Message, Error>? in
                r.running = nil
                guard !r.waiters.isEmpty else {
                    r.ready = result
                    return nil
                }
                let first = r.waiters.removeFirst().continuation
                if !r.waiters.isEmpty {
                    r.running = self.startRead()
                }
                return first
            }
            waiter?.resume(with: result)
        }
    }

    /// Sends a ping and waits for the pong.
    public func ping() async throws {
        let task = self.task
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    public func close(code: Int, reason: Data?) async {
        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: reason)
    }

    private func mapped(_ error: any Error) -> any Error {
        if task.closeCode != .invalid {
            return WebSocketClosed(code: task.closeCode.rawValue, reason: task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? "")
        }
        if let urlError = error as? URLError, urlError.code == .timedOut { return APIError.timeout(cause: urlError) }
        return APIError.connection(cause: error)
    }
}

/// A pool of WebSockets to one service: opened ahead of time, reused between segments, closed after
/// `maxSessionDuration`. It is `ConnectionPool` with a request to open.
public final class WebSocketPool: Sendable {
    /// One pooled socket.
    public final class Socket: Sendable {
        public let connection: any WebSocketConnection
        init(_ connection: any WebSocketConnection) { self.connection = connection }
    }

    public let pool: ConnectionPool<Socket>
    public let options: APIConnectOptions

    /// `request` is built for each new socket, so a changed key or voice takes effect after `invalidate()`.
    public init(transport: any WebSocketTransport, options: APIConnectOptions = .default, maxSessionDuration: Double? = nil,
                markRefreshedOnGet: Bool = false, request: @escaping @Sendable () throws -> URLRequest) {
        self.options = options
        pool = ConnectionPool<Socket>(
            maxSessionDuration: maxSessionDuration,
            markRefreshedOnGet: markRefreshedOnGet,
            connect: { timeout in
                var urlRequest = try request()
                urlRequest.timeoutInterval = timeout
                return Socket(try await transport.connect(urlRequest))
            },
            close: { socket in await socket.connection.close() },
            connectTimeout: options.timeout)
    }

    public func prewarm() async { await pool.prewarm() }

    /// A socket for the body; returned to the pool afterwards, or dropped when the body throws.
    public func withConnection<T: Sendable>(_ body: @Sendable (any WebSocketConnection) async throws -> T) async throws -> T {
        try await pool.withConnection(timeout: options.timeout) { socket in try await body(socket.connection) }
    }

    public func get() async throws -> Socket { try await pool.get(timeout: options.timeout) }
    public func put(_ socket: Socket) async { await pool.put(socket) }
    public func remove(_ socket: Socket) async { await pool.remove(socket) }
    public func invalidate() async { await pool.invalidate() }
    public func close() async { await pool.close() }
}
