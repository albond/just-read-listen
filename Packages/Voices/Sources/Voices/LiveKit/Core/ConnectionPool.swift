// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/utils/connection_pool.py (ConnectionPool).

import Foundation
import Synchronization

/// `ConnectionPool`: keeps lasting connections such as WebSockets, reuses them, and reconnects after
/// `maxSessionDuration`.
///
/// Upstream keeps the free connections in a `set` and takes an arbitrary one; here the most recently returned
/// one is taken. Upstream's `asyncio.Lock` is an `AsyncLock`, since an actor alone lets calls interleave at
/// every `await`.
public actor ConnectionPool<Connection: AnyObject & Sendable> {
    public typealias Connect = @Sendable (_ timeout: Double) async throws -> Connection
    public typealias Close = @Sendable (Connection) async throws -> Void

    private let maxSessionDuration: Double?
    private let markRefreshedOnGet: Bool
    private let connectCallback: Connect?
    private let closeCallback: Close?
    private let connectTimeout: Double
    private let lock = AsyncLock()
    private let clock: @Sendable () -> Double

    /// connection → when it connected
    private(set) var connections: [ObjectIdentifier: (Connection, Double)] = [:]
    private(set) var available: [Connection] = []
    /// connections to close at the next drain
    private(set) var toClose: [Connection] = []
    /// connections invalidated while checked out: they stay usable for their holder and are closed once returned
    private(set) var retired: [ObjectIdentifier: Connection] = [:]
    /// bumped by `invalidate()`, so a handshake already in flight can be seen as stale
    private var invalidations = 0
    private(set) var prewarmTask: Task<Void, Never>?

    /// Timing of the last `get()`.
    public private(set) var lastAcquireTime: Double = 0
    public private(set) var lastConnectionReused = false

    public init(maxSessionDuration: Double? = nil, markRefreshedOnGet: Bool = false, connect: Connect? = nil,
                close: Close? = nil, connectTimeout: Double = 10.0,
                clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.maxSessionDuration = maxSessionDuration
        self.markRefreshedOnGet = markRefreshedOnGet
        self.connectCallback = connect
        self.closeCallback = close
        self.connectTimeout = connectTimeout
        self.clock = clock
    }

    public enum Failure: Error, Sendable { case noConnectCallback }

    private func connect(timeout: Double) async throws -> Connection {
        guard let connectCallback else { throw Failure.noConnectCallback }
        var connection: Connection
        while true {
            let seen = invalidations
            connection = try await connectCallback(timeout)
            if seen == invalidations { break }
            // the options changed during the handshake, so this socket carries the old ones: close it here
            toClose.append(connection)
            await drainToClose()
        }
        connections[ObjectIdentifier(connection)] = (connection, clock())
        return connection
    }

    private func drainToClose() async {
        while let connection = toClose.popLast() {
            do {
                try await closeCallback?(connection)
            } catch is CancellationError {
                // nothing else owns it: put it back before unwinding, or it stays open for good
                toClose.append(connection)
                return
            } catch {
                // upstream logs "error closing connection"
            }
        }
    }

    /// `connection(timeout=)`: a connection for the body, returned afterwards, or removed when the body throws.
    public func withConnection<T: Sendable>(timeout: Double, _ body: @Sendable (Connection) async throws -> T) async throws -> T {
        let connection = try await get(timeout: timeout)
        do {
            let value = try await body(connection)
            put(connection)
            return value
        } catch {
            remove(connection)
            throw error
        }
    }

    /// `get(timeout=)`: a free connection that has not expired, or a new one.
    public func get(timeout: Double) async throws -> Connection {
        await lock.lock()
        defer { lock.unlock() }
        await drainToClose()
        let now = clock()

        // reuse a free connection that has not expired
        while let connection = available.popLast() {
            let id = ObjectIdentifier(connection)
            if let connectedAt = connections[id]?.1, maxSessionDuration == nil || now - connectedAt <= maxSessionDuration! {
                if markRefreshedOnGet { connections[id] = (connection, now) }
                lastAcquireTime = 0
                lastConnectionReused = true
                return connection
            }
            // expired
            remove(connection)
        }

        let started = ContinuousClock.now
        let connection = try await connect(timeout: timeout)
        let elapsed = ContinuousClock.now - started
        lastAcquireTime = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        lastConnectionReused = false
        return connection
    }

    /// `put(conn)`: free for reuse, unless it was removed; a retired connection is closed instead.
    public func put(_ connection: Connection) {
        let id = ObjectIdentifier(connection)
        if retired[id] != nil {
            remove(connection)
            return
        }
        if connections[id] != nil, !available.contains(where: { $0 === connection }) {
            available.append(connection)
        }
    }

    /// `remove(conn)`: closed at the next drain.
    public func remove(_ connection: Connection) {
        let id = ObjectIdentifier(connection)
        available.removeAll { $0 === connection }
        if retired.removeValue(forKey: id) != nil {
            addToClose(connection)
            return
        }
        if connections.removeValue(forKey: id) != nil {
            addToClose(connection)
        }
    }

    private func addToClose(_ connection: Connection) {
        if !toClose.contains(where: { $0 === connection }) { toClose.append(connection) }
    }

    /// `invalidate()`: stop reusing every connection. Free ones are closed at the next drain; checked-out ones
    /// keep working for their holder and are closed when returned. A handshake in flight is discarded.
    public func invalidate() {
        invalidations += 1
        for (id, entry) in connections {
            if available.contains(where: { $0 === entry.0 }) {
                addToClose(entry.0)
            } else {
                retired[id] = entry.0
            }
        }
        connections.removeAll()
        available.removeAll()
    }

    /// `prewarm()`: opens a connection in the background when there is none.
    public func prewarm() {
        if let task = prewarmTask {
            if !task.isCancelled && !prewarmDone { return }
            prewarmTask = nil
        }
        if !connections.isEmpty { return }
        prewarmDone = false
        prewarmTask = Task { await self.runPrewarm() }
    }

    private var prewarmDone = true

    private func runPrewarm() async {
        defer { prewarmDone = true }
        await lock.lock()
        defer { lock.unlock() }
        guard connections.isEmpty else { return }
        do {
            let connection = try await connect(timeout: connectTimeout)
            available.append(connection)
        } catch {
            // upstream logs only the error's type: its details can hold request headers or credentials
        }
    }

    /// Waits for a prewarm in flight. For tests.
    func waitForPrewarm() async { await prewarmTask?.value }

    /// `aclose()`: closes every connection, retired ones too.
    public func close() async {
        if let task = prewarmTask {
            task.cancel()
            await task.value
        }
        invalidate()
        for connection in retired.values { addToClose(connection) }
        retired.removeAll()
        await drainToClose()
    }

    /// Sets when a connection connected. For tests that simulate expiry.
    func setConnectedAt(_ connection: Connection, _ time: Double) {
        connections[ObjectIdentifier(connection)] = (connection, time)
    }

    func isTracked(_ connection: Connection) -> Bool { connections[ObjectIdentifier(connection)] != nil }
    func isAvailable(_ connection: Connection) -> Bool { available.contains { $0 === connection } }
    var pendingCloseCount: Int { toClose.count }
    var connectionCount: Int { connections.count }
    var availableCount: Int { available.count }
}

/// A first-in, first-out lock for async code: `asyncio.Lock`.
public final class AsyncLock: Sendable {
    private struct State {
        var locked = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func lock() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                if s.locked {
                    s.waiters.append(continuation)
                    return false
                }
                s.locked = true
                return true
            }
            if resumeNow { continuation.resume() }
        }
    }

    public func unlock() {
        let next = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if s.waiters.isEmpty {
                s.locked = false
                return nil
            }
            return s.waiters.removeFirst()
        }
        next?.resume()
    }
}
