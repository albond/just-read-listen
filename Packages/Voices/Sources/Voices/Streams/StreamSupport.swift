// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source of `Chan`: livekit-agents/livekit/agents/utils/aio/channel.py. The rest of this file is ours.

import Foundation
import Synchronization

// Our glue between the ported provider streams and `SpeechSession`. Only `Chan` follows an upstream type
// (`livekit.agents.utils.aio.Chan`); the rest is ours.

// MARK: Identity

/// Which identity headers the provider streams send: the app's own by default, or the upstream's (`.upstream`).
public enum ProviderIdentity: Sendable, Hashable {
    case upstream
    case app

    /// What the streams send unless told otherwise.
    public static let current: ProviderIdentity = .app
    /// The app's own name, as the existing engines send it.
    public static let appName = "JustReadListen"
    /// The upstream plugin version the ported user agents carry.
    public static let upstreamPluginVersion = "1.9.0"
}

// MARK: Channel

/// `utils.aio.Chan`: an unbounded queue with `send_nowait`, `recv` and `close`. A closed channel still gives
/// out what it holds, then fails with `Closed` (upstream's `ChanClosed`).
public final class Chan<Element: Sendable>: Sendable {
    public struct Closed: Error, Sendable, Hashable {}

    private struct State {
        var buffer: [Element] = []
        var closed = false
        var waiters: [(UInt64, CheckedContinuation<Element?, Error>)] = []
        var nextID: UInt64 = 0
        var pending: Set<UInt64> = []
    }

    private let state = Mutex(State())

    public init() {}

    public var isClosed: Bool { state.withLock { $0.closed } }
    var trackedWaitersCount: Int { state.withLock { $0.pending.count + $0.waiters.count } }

    /// `send_nowait`: fails when the channel is closed.
    public func send(_ value: Element) throws(Closed) {
        let waiter = try state.withLock { s throws(Closed) -> CheckedContinuation<Element?, Error>? in
            if s.closed { throw Closed() }
            if !s.waiters.isEmpty { return s.waiters.removeFirst().1 }
            s.buffer.append(value)
            return nil
        }
        waiter?.resume(returning: value)
    }

    /// `recv_nowait` without the error: nil when empty.
    public func recvNowait() -> Element? {
        state.withLock { s in s.buffer.isEmpty ? nil : s.buffer.removeFirst() }
    }

    /// `close()`: waiting receivers fail with `Closed`.
    public func close() {
        let waiters = state.withLock { s -> [CheckedContinuation<Element?, Error>] in
            s.closed = true
            defer { s.waiters = [] }
            return s.waiters.map(\.1)
        }
        waiters.forEach { $0.resume(throwing: Closed()) }
    }

    /// `await recv()`.
    public func recv() async throws -> Element {
        guard let value = try await recv(timeout: nil) else { throw Closed() }
        return value
    }

    /// `await asyncio.wait_for(recv(), timeout)`: nil when nothing came in time. A zero timeout returns what is
    /// already there, or nil, as `wait_for` with a zero timeout does. The receiver that takes a value is decided
    /// under the lock, so no value is lost to a timeout.
    public func recv(timeout: Double?) async throws -> Element? {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            s.pending.insert(s.nextID)
            return s.nextID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Element?, Error>) in
                let now = state.withLock { s -> ChanReceive<Element> in
                    guard s.pending.remove(id) != nil else { return .cancelled }
                    if !s.buffer.isEmpty { return .value(s.buffer.removeFirst()) }
                    if s.closed { return .closed }
                    if let timeout, timeout <= 0 { return .timedOut }
                    s.waiters.append((id, continuation))
                    return .wait
                }
                switch now {
                case .value(let v): continuation.resume(returning: v)
                case .closed: continuation.resume(throwing: Closed())
                case .timedOut: continuation.resume(returning: nil)
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .wait:
                    if let timeout {
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(timeout))
                            self?.expire(id, with: nil)
                        }
                    }
                }
            }
        } onCancel: {
            let removed = state.withLock { s -> CheckedContinuation<Element?, Error>? in
                if s.pending.remove(id) != nil { return nil }
                if let index = s.waiters.firstIndex(where: { $0.0 == id }) { return s.waiters.remove(at: index).1 }
                return nil
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    private func expire(_ id: UInt64, with value: Element?) {
        let waiter = state.withLock { s -> CheckedContinuation<Element?, Error>? in
            guard let index = s.waiters.firstIndex(where: { $0.0 == id }) else { return nil }
            return s.waiters.remove(at: index).1
        }
        waiter?.resume(returning: value)
    }
}

private enum ChanReceive<Element> { case value(Element), closed, timedOut, cancelled, wait }

// MARK: Future

/// An `asyncio.Future[None]`: set once, with a result or an error; any number of tasks wait for it. A waiting
/// task that is cancelled stops waiting without touching the future.
public final class Waiter: Sendable {
    private struct State {
        var result: Result<Void, Error>?
        var cancelled = false
        var waiters: [(UInt64, CheckedContinuation<Void, Error>)] = []
        var nextID: UInt64 = 0
        var pending: Set<UInt64> = []
    }

    private let state = Mutex(State())

    public init() {}

    /// `done()`.
    public var isDone: Bool { state.withLock { $0.result != nil } }
    /// `cancelled()`.
    public var isCancelled: Bool { state.withLock { $0.cancelled } }
    var trackedWaitersCount: Int { state.withLock { $0.pending.count + $0.waiters.count } }
    /// The error it was set with, when it was.
    public var error: Error? {
        state.withLock { s in if case .failure(let e)? = s.result { e } else { nil } }
    }

    /// `set_result(None)`; ignored when already done (callers check `done()` first upstream).
    public func succeed() { finish(.success(())) }
    /// `set_exception(error)`.
    public func fail(_ error: Error) { finish(.failure(error)) }
    /// `cancel()`.
    public func cancel() {
        state.withLock { s in if s.result == nil { s.cancelled = true } }
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Void, Error>) {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            guard s.result == nil else { return [] }
            s.result = result
            defer { s.waiters = [] }
            return s.waiters.map(\.1)
        }
        waiters.forEach { $0.resume(with: result) }
    }

    /// `await future`.
    public func wait() async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            s.pending.insert(s.nextID)
            return s.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let result = state.withLock { s -> Result<Void, Error>? in
                    guard s.pending.remove(id) != nil else { return .failure(CancellationError()) }
                    if let result = s.result { return result }
                    s.waiters.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Void, Error>? in
                if s.pending.remove(id) != nil { return nil }
                guard let index = s.waiters.firstIndex(where: { $0.0 == id }) else { return nil }
                return s.waiters.remove(at: index).1
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

// MARK: Timeouts

/// `asyncio.TimeoutError` from `wait_for` and `ws.receive(timeout=)`.
public struct StreamTimeout: Error, Sendable, Hashable {}

/// `asyncio.wait_for(body(), timeout)`: the body's result, or `StreamTimeout` once the duration is up (the body is
/// cancelled then).
public func withStreamTimeout<T: Sendable>(_ duration: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration > .zero ? duration : .zero)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else { throw StreamTimeout() }
        return value
    }
}

/// `asyncio.wait_for(body(), timeout)` with timeout in seconds.
public func withStreamTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withStreamTimeout(.seconds(max(0, seconds)), body)
}

public extension WebSocketConnection {
    /// `ws.receive(timeout=)`.
    func receive(timeout: Double) async throws -> WebSocketMessage {
        try await withStreamTimeout(timeout) { try await self.receive() }
    }
}

// MARK: JSON as Python reads it

public extension PyJSON {
    /// Python truthiness of a decoded value: `if data.get("audio"):`.
    var isTrue: Bool {
        switch self {
        case .null: false
        case .bool(let b): b
        case .int(let i): i != 0
        case .float(let d): d != 0
        case .string(let s): !s.isEmpty
        case .array(let a): !a.isEmpty
        case .object(let o): !o.isEmpty
        }
    }

    /// `data.get(key)` that is truthy, else nil.
    func getTruthy(_ key: String) -> PyJSON? {
        guard let value = self[key], value.isTrue else { return nil }
        return value
    }

    /// `key in data`.
    func hasKey(_ key: String) -> Bool {
        if case .object(let pairs) = self { return pairs.contains { $0.0 == key } }
        return false
    }

    var asInt: Int? {
        switch self {
        case .int(let i): i
        case .float(let d) where d.isFinite && d == d.rounded() && d >= Double(Int.min) && d < Double(Int.max): Int(d)
        default: nil
        }
    }

    /// Python's truthiness of a decoded value (alias for `isTrue`).
    var pyTruthy: Bool { isTrue }

    /// `d.get(key, {})` chains read as Python does: a missing key or a value that is not a dict gives nil.
    func pyGet(_ keys: String...) -> PyJSON? {
        var current: PyJSON? = self
        for key in keys { current = current?[key] }
        return current
    }

    /// An integer value (not a bool or a float).
    var pyInt: Int? {
        switch self {
        case .int(let i): i
        default: nil
        }
    }

    var asBool: Bool? { if case .bool(let b) = self { b } else { nil } }

    /// The object's keys and values in order.
    var objectPairs: [(String, PyJSON)] { if case .object(let p) = self { p } else { [] } }

    /// A copy with a key set: replaced in place when present, appended when not (a Python dict assignment).
    func settingKey(_ key: String, _ value: PyJSON) -> PyJSON {
        var pairs = self.objectPairs
        if let index = pairs.firstIndex(where: { $0.0 == key }) { pairs[index].1 = value } else { pairs.append((key, value)) }
        return .object(pairs)
    }
}

// MARK: Segment output

/// The `AudioEmitter` a ported stream writes into for one try of one segment: audio pieces, timed transcript,
/// and the segment markers the retry loop counts. Each piece is handed on at once as a `SpeechEvent`; words are
/// held until the first audio of the try, so a try that is retried leaves no stray words behind.
public final class SegmentOutput: Sendable {
    /// What the words of this output are: whole words or single characters.
    public enum TimedUnit: Sendable, Hashable { case words, characters }

    public let segmentID: String
    public let encoding: AudioEncoding
    public let unit: TimedUnit
    private let durationOf: @Sendable (Data) -> Double
    private let progress: RetryLoop.StreamAttempt?
    private let emit: @Sendable (SpeechEvent) -> Void

    private struct State {
        var audio: [Data] = []
        var words: [TimedString] = []
        var pushes = 0
        var pending: [TimedString] = []
        var audioSeen = false
        var segments: [String] = []
        var ended = false
    }

    private let state = Mutex(State())

    public init(segmentID: String = LiveKitTokenizer.shortUUID(), encoding: AudioEncoding, unit: TimedUnit = .words,
                progress: RetryLoop.StreamAttempt? = nil, duration: (@Sendable (Data) -> Double)? = nil,
                emit: @escaping @Sendable (SpeechEvent) -> Void = { _ in }) {
        self.segmentID = segmentID
        self.encoding = encoding
        self.unit = unit
        self.progress = progress
        self.durationOf = duration ?? SegmentOutput.defaultDuration(encoding)
        self.emit = emit
    }

    /// Seconds of audio in a piece: exact for PCM; for compressed audio any bytes count as a little audio, since
    /// upstream decodes the frames to know and here the player does.
    public static func defaultDuration(_ encoding: AudioEncoding) -> @Sendable (Data) -> Double {
        switch encoding {
        case .pcm16(let rate, let channels):
            return { Double($0.count) / Double(2 * max(1, channels) * max(1, rate)) }
        default:
            return { $0.isEmpty ? 0 : 0.001 }
        }
    }

    /// `start_segment(segment_id=)`.
    public func startSegment(segmentID id: String = "") {
        state.withLock { $0.segments.append(id) }
        progress?.startSegment()
    }

    /// `push(data)`.
    public func push(_ data: Data) {
        let pending = state.withLock { s -> [TimedString] in
            s.audio.append(data)
            guard !data.isEmpty else { return [] }
            s.audioSeen = true
            defer { s.pending = [] }
            return s.pending
        }
        progress?.pushed(duration: durationOf(data))
        if !pending.isEmpty { emit(.words(segmentID: segmentID, pending)) }
        if !data.isEmpty { emit(.audio(segmentID: segmentID, data, encoding)) }
    }

    /// `push_timed_transcript(words)`.
    public func pushTimedTranscript(_ words: [TimedString]) {
        let now = state.withLock { s -> Bool in
            s.pushes += 1
            s.words += words
            if !s.audioSeen { s.pending += words }
            return s.audioSeen
        }
        if now, !words.isEmpty { emit(.words(segmentID: segmentID, words)) }
    }

    public func pushTimedTranscript(_ word: TimedString) { pushTimedTranscript([word]) }

    /// `flush()`: whole segments are handed on as they come, so nothing is held.
    public func flush() {}
    /// `end_segment()`.
    public func endSegment() { state.withLock { $0.ended = true } }
    /// `end_input()`.
    public func endInput() { state.withLock { $0.ended = true } }

    public var audioChunks: [Data] { state.withLock { $0.audio } }
    public var timedWords: [TimedString] { state.withLock { $0.words } }
    public var timedTranscriptPushes: Int { state.withLock { $0.pushes } }
    public var startedSegments: [String] { state.withLock { $0.segments } }
    public var isEnded: Bool { state.withLock { $0.ended } }

    /// Words still held because no audio came; given out at the end of a successful try.
    func releasePending() {
        let pending = state.withLock { s -> [TimedString] in defer { s.pending = [] }; return s.pending }
        if !pending.isEmpty { emit(.words(segmentID: segmentID, pending)) }
    }

    /// The whole segment as a clip, with its times placed in the text.
    public func clip(text: String) -> SpeechClip {
        let (audio, words) = state.withLock { ($0.audio, $0.words) }
        let characters = unit == .characters ? words : []
        let plain = unit == .words ? words : []
        switch encoding {
        case .pcm16(let rate, let channels):
            return ClipBridge.clip(pcm: audio.reduce(into: Data()) { $0.append($1) }, sampleRate: rate, channels: channels,
                                   text: text, words: plain, characters: characters)
        default:
            return ClipBridge.clip(encoded: audio, format: encoding.clipFormat, text: text, words: plain, characters: characters)
        }
    }
}

// MARK: Ordered session

/// A `SpeechSession` over a ported provider stream: each pushed segment is one stream run, up to `maxInFlight` at once,
/// with events delivered in push order.
public final class StreamedSegmentSession: SpeechSession, Sendable {
    /// One try of one segment: upstream's `_run(output_emitter)`.
    public typealias Run = @Sendable (_ segment: TextSegment, _ attempt: Int, _ output: SegmentOutput) async throws -> Void
    public typealias MakeOutput = @Sendable (_ segment: TextSegment, _ progress: RetryLoop.StreamAttempt,
                                             _ emit: @escaping @Sendable (SpeechEvent) -> Void) -> SegmentOutput
    /// All the work of one segment: its events go to `emit`, starting with `started`; a thrown error ends the
    /// session once the segments before it are out.
    public typealias Work = @Sendable (_ segment: TextSegment, _ emit: @escaping @Sendable (SpeechEvent) -> Void) async throws -> Void

    public nonisolated let events: AsyncThrowingStream<SpeechEvent, Error>
    private let output: AsyncThrowingStream<SpeechEvent, Error>.Continuation
    private let input: AsyncStream<TextSegment>.Continuation

    private struct Slot {
        var held: [SpeechEvent] = []
        var done = false
        var error: Error?
    }

    private struct State {
        /// The segments begun and not yet passed by the head, by their place in push order.
        var slots: [Int: Slot] = [:]
        var next = 0
        var head = 0
        var inputEnded = false
        var finished = false
        /// The running segments' tasks, by place.
        var tasks: [Int: Task<Void, Never>] = [:]
        var dispatcher: Task<Void, Never>?
        /// Segments pushed and not begun yet.
        var pending: Set<String> = []
    }

    private let state = Mutex(State())
    private let slotsFree: AsyncSemaphore
    private let onClose: @Sendable () async -> Void

    /// A session over a ported stream: each segment runs `run` under upstream's retry loop. `onSegmentEnd` is
    /// told when a segment is done with, so per-segment state can be let go.
    public convenience init(options: APIConnectOptions, maxInFlight: Int = 2, sleep: @escaping RetryLoop.Sleep = RetryLoop.taskSleep,
                            lookup: SegmentSession.Lookup? = nil, store: SegmentSession.Store? = nil,
                            makeOutput: @escaping MakeOutput, run: @escaping Run,
                            onSegmentEnd: (@Sendable (String) -> Void)? = nil,
                            onClose: @escaping @Sendable () async -> Void = {}) {
        self.init(maxInFlight: maxInFlight, work: { segment, emit in
            defer { onSegmentEnd?(segment.id) }
            try await Self.process(segment, emit: emit, options: options, sleep: sleep, lookup: lookup, store: store,
                                   makeOutput: makeOutput, run: run)
        }, onClose: onClose)
    }

    /// A session that runs `work` for each segment, up to `maxInFlight` at once, its events in push order.
    public init(maxInFlight: Int, work: @escaping Work, onClose: @escaping @Sendable () async -> Void = {}) {
        let (events, output) = AsyncThrowingStream<SpeechEvent, Error>.makeStream()
        let (segments, input) = AsyncStream<TextSegment>.makeStream()
        self.events = events
        self.output = output
        self.input = input
        self.slotsFree = AsyncSemaphore(max(1, maxInFlight))
        self.onClose = onClose
        let dispatcher = Task { [weak self, slotsFree] in
            for await segment in segments {
                // a segment dropped while it waited is passed over without taking a slot
                guard self?.isPending(segment.id) ?? false else { continue }
                guard await slotsFree.acquire() else { return }
                guard let self, !Task.isCancelled else { slotsFree.release(); return }
                guard self.begin(segment, work: work) else { slotsFree.release(); continue }
            }
            self?.inputFinished()
        }
        state.withLock { $0.dispatcher = dispatcher }
        // Cancels in a task of its own: a cancelled reader ends the stream while the runtime holds that task's lock,
        // and a segment yielding to the reader under `state` waits for the same task lock, so taking `state` here
        // would deadlock the two. The task holds the session, so the work is cancelled even if nobody else does.
        // A segment pushed in the moment before it runs may still begin; it is cancelled right after.
        output.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { self.cancelAll() }
        }
    }

    private func isPending(_ id: String) -> Bool {
        state.withLock { $0.pending.contains(id) }
    }

    /// Takes a slot for the segment and starts its work; false when it was dropped meanwhile.
    private func begin(_ segment: TextSegment, work: @escaping Work) -> Bool {
        state.withLock { s in
            guard s.pending.remove(segment.id) != nil, !s.finished else { return false }
            let index = s.next
            s.next += 1
            s.slots[index] = Slot()
            s.tasks[index] = Task {
                defer {
                    self.state.withLock { _ = $0.tasks.removeValue(forKey: index) }
                    self.slotsFree.release()
                }
                // The task holds the stream already, so the events do too.
                let emit: @Sendable (SpeechEvent) -> Void = { event in self.deliver(event, at: index) }
                do {
                    try await work(segment, emit)
                    self.complete(index, error: nil)
                } catch {
                    self.complete(index, error: error)
                }
            }
            return true
        }
    }

    private static func process(_ segment: TextSegment, emit: @escaping @Sendable (SpeechEvent) -> Void, options: APIConnectOptions,
                                sleep: @escaping RetryLoop.Sleep, lookup: SegmentSession.Lookup?, store: SegmentSession.Store?,
                                makeOutput: MakeOutput, run: Run) async throws {
        emit(.started(segmentID: segment.id))
        if PyString.strip(segment.text).isEmpty {
            emit(.finished(segmentID: segment.id, SpeechClip(audio: Data(), format: "wav")))
            return
        }
        if let lookup, let cached = await lookup(segment.request) {
            emit(.audio(segmentID: segment.id, cached.audio, ClipBridge.encoding(of: cached)))
            emit(.finished(segmentID: segment.id, cached))
            return
        }
        let last = Mutex<SegmentOutput?>(nil)
        try await RetryLoop.streamed(pushedText: { segment.text }, expectedSegments: { 1 }, options: options, sleep: sleep,
                                     delay: ClipBridge.honouringRetryAfter) { attempt, progress in
            let out = makeOutput(segment, progress, emit)
            last.withLock { $0 = out }
            do {
                try await run(segment, attempt, out)
            } catch {
                throw ClipBridge.apiError(error)
            }
        }
        guard let out = last.withLock({ $0 }) else { return }
        out.releasePending()
        let clip = out.clip(text: segment.text)
        if let store, !clip.audio.isEmpty { await store(segment.request, clip) }
        emit(.finished(segmentID: segment.id, clip))
    }

    private func deliver(_ event: SpeechEvent, at index: Int) {
        state.withLock { s in
            guard !s.finished, s.slots[index] != nil else { return }
            if index == s.head { output.yield(event) } else { s.slots[index]?.held.append(event) }
        }
    }

    private func complete(_ index: Int, error: Error?) {
        let end = state.withLock { s -> End? in
            guard s.slots[index] != nil else { return nil }
            s.slots[index]?.done = true
            s.slots[index]?.error = error
            return advance(&s)
        }
        finish(end)
    }

    private enum End { case done, failed(Error) }

    /// Moves the head past finished segments, handing on what the next one held. The stream is finished by
    /// the caller once the lock is let go, since finishing runs `onTermination`, which cancels the work.
    private func advance(_ s: inout State) -> End? {
        while !s.finished, let slot = s.slots[s.head], slot.done {
            if let error = slot.error {
                s.finished = true
                return .failed(error)
            }
            s.slots[s.head] = nil
            s.head += 1
            if let held = s.slots[s.head]?.held, !held.isEmpty {
                for event in held { output.yield(event) }
                s.slots[s.head]?.held = []
            }
        }
        if !s.finished, s.inputEnded, s.head == s.next, s.pending.isEmpty {
            s.finished = true
            return .done
        }
        return nil
    }

    private func finish(_ end: End?) {
        switch end {
        case .done?: output.finish()
        case .failed(let error)?: output.finish(throwing: error)
        case nil: break
        }
    }

    private func inputFinished() {
        let end = state.withLock { s -> End? in
            s.inputEnded = true
            // what is still pending was dropped after the dispatcher passed it
            s.pending = []
            return advance(&s)
        }
        finish(end)
    }

    private func cancelAll() {
        let tasks = state.withLock { s -> [Task<Void, Never>] in
            s.finished = true
            return Array(s.tasks.values) + [s.dispatcher].compactMap { $0 }
        }
        tasks.forEach { $0.cancel() }
    }

    public func push(_ segment: TextSegment) async throws {
        try state.withLock { s throws(BufferedTokenStream.Failure) in
            guard !s.inputEnded, !s.finished else { throw BufferedTokenStream.Failure.closed }
            s.pending.insert(segment.id)
        }
        input.yield(segment)
    }

    /// Each segment is one whole upstream turn, so there is nothing held back to flush.
    public func flush() async throws {
        guard !state.withLock({ $0.finished }) else { throw BufferedTokenStream.Failure.closed }
    }

    public func endInput() async throws {
        state.withLock { $0.inputEnded = true }
        input.finish()
    }

    /// Drops a segment that has not begun; one that has goes on, so the speech paid for is still had.
    public func cancel(segmentID: String) async -> Bool {
        state.withLock { $0.pending.remove(segmentID) != nil }
    }

    public func close() async {
        input.finish()
        cancelAll()
        output.finish()
        await onClose()
    }

    /// How many segments are kept track of: running or waiting for earlier ones. For tests.
    var trackedSegments: Int { state.withLock { $0.slots.count + $0.tasks.count } }
}

/// A counting semaphore for async code. A waiting task that is cancelled stops waiting (and gets no slot).
public final class AsyncSemaphore: Sendable {
    private struct State {
        var free: Int
        var waiters: [(UInt64, CheckedContinuation<Bool, Never>)] = []
        var nextID: UInt64 = 0
        var pending: Set<UInt64> = []
    }

    private let state: Mutex<State>

    public init(_ count: Int) { state = Mutex(State(free: count)) }

    var trackedWaitersCount: Int { state.withLock { $0.pending.count + $0.waiters.count } }

    /// Waits for a slot; false when the task was cancelled instead.
    @discardableResult
    public func acquire() async -> Bool {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            s.pending.insert(s.nextID)
            return s.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let now = state.withLock { s -> Bool? in
                    guard s.pending.remove(id) != nil else { return false }
                    if s.free > 0 { s.free -= 1; return true }
                    s.waiters.append((id, continuation))
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Bool, Never>? in
                if s.pending.remove(id) != nil { return nil }
                guard let index = s.waiters.firstIndex(where: { $0.0 == id }) else { return nil }
                return s.waiters.remove(at: index).1
            }
            waiter?.resume(returning: false)
        }
    }

    public func release() {
        let next = state.withLock { s -> CheckedContinuation<Bool, Never>? in
            if s.waiters.isEmpty { s.free += 1; return nil }
            return s.waiters.removeFirst().1
        }
        next?.resume(returning: true)
    }
}

// MARK: Shared clients

/// Keeps one provider client (with its sockets) per configuration, so sessions opened one after another reuse
/// the warm connection. Keyed by the configuration and the transport object.
public final class StreamClients: Sendable {
    private let clients = Mutex<[String: any Sendable]>([:])

    public init() {}

    public static let shared = StreamClients()

    public func client<C: Sendable>(_ key: String, transport: any WebSocketTransport, make: () -> C) -> C {
        let full = key + "|" + Self.identity(of: transport)
        return clients.withLock { map in
            if let existing = map[full] as? C { return existing }
            let made = make()
            map[full] = made
            return made
        }
    }

    /// The clients of one kind whose key starts with a prefix, for this transport.
    public func clients<C: Sendable>(withPrefix prefix: String, transport: any WebSocketTransport) -> [C] {
        let suffix = "|" + Self.identity(of: transport)
        return clients.withLock { map in
            map.filter { $0.key.hasPrefix(prefix) && $0.key.hasSuffix(suffix) }.compactMap { $0.value as? C }
        }
    }

    /// Takes out the clients whose key starts with `prefix` (one service's), whatever their transport, and gives
    /// them to the caller to close.
    public func remove(prefix: String) -> [any Sendable] {
        clients.withLock { map in
            let taken = map.filter { $0.key.hasPrefix(prefix) }
            for key in taken.keys { map[key] = nil }
            return Array(taken.values)
        }
    }

    /// How many clients are kept. For tests.
    public var count: Int { clients.withLock { $0.count } }

    public func removeAll() -> [any Sendable] {
        clients.withLock { map in defer { map = [:] }; return Array(map.values) }
    }

    static func identity(of transport: any WebSocketTransport) -> String {
        if type(of: transport) is AnyObject.Type { return String(ObjectIdentifier(transport as AnyObject).hashValue) }
        return String(describing: type(of: transport))
    }

    /// A short stable digest of the key, so a configuration key never carries a credential in clear.
    public static func fingerprint(_ secret: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in secret.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}

// MARK: Errors

extension APIError {
    /// An HTTP answer that is not 2xx, as aiohttp's `raise_for_status()` then the plugin's
    /// `APIStatusError(message=e.message, status_code=e.status, …)` make it: the message is the reason phrase.
    static func raisedForStatus(_ response: HTTPURLResponse, requestID: String? = nil) -> APIError {
        var error = APIError.status(APIError.httpReasonPhrases[response.statusCode] ?? "", statusCode: response.statusCode,
                                    requestID: requestID)
        if response.statusCode == 429, let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds) {
            error.retryAfter = wait
        }
        return error
    }
}

/// Reads an HTTP stream's pieces, stopping early on cancellation.
func collect(_ stream: AsyncThrowingStream<Data, Error>) async throws -> Data {
    var data = Data()
    for try await piece in stream { data.append(piece) }
    return data
}

public extension PyJSON {
    /// `repr()` of the decoded value, as an f-string writes a dict: `{'type': 'error', 'code': 1, 'ok': True}`.
    var pythonRepr: String {
        switch self {
        case .null:
            return "None"
        case .bool(let b):
            return b ? "True" : "False"
        case .int(let i):
            return String(i)
        case .float(let d):
            return d.isNaN ? "nan" : d.isInfinite ? (d < 0 ? "-inf" : "inf") : PyString.repr(d)
        case .string(let s):
            return PyString.repr(s)
        case .array(let a):
            return "[" + a.map(\.pythonRepr).joined(separator: ", ") + "]"
        case .object(let pairs):
            var order: [String] = []
            var values: [String: PyJSON] = [:]
            for (key, item) in pairs {
                if values[key] == nil { order.append(key) }
                values[key] = item
            }
            return "{" + order.map { PyString.repr($0) + ": " + values[$0]!.pythonRepr }.joined(separator: ", ") + "}"
        }
    }
}

/// A pool of sockets to one address, shared by the sessions that use the same key and settings, with the
/// handshake as upstream's `_connect_ws` makes it. Connection settings can change (`update_options`), after
/// which the pool is invalidated, as upstream does.
public final class SocketPool: Sendable {
    public typealias Connect = @Sendable (_ timeout: Double) async throws -> any WebSocketConnection

    public let pool: ConnectionPool<WebSocketPool.Socket>

    public init(maxSessionDuration: Double?, markRefreshedOnGet: Bool, connectTimeout: Double = APIConnectOptions.default.timeout,
                close: (@Sendable (any WebSocketConnection) async -> Void)? = nil, connect: @escaping Connect) {
        let closer = close ?? { await $0.close() }
        pool = ConnectionPool(maxSessionDuration: maxSessionDuration, markRefreshedOnGet: markRefreshedOnGet,
                              connect: { timeout in WebSocketPool.Socket(try await connect(timeout)) },
                              close: { socket in await closer(socket.connection) },
                              connectTimeout: connectTimeout)
    }

    public func prewarm() async { await pool.prewarm() }
    public func invalidate() async { await pool.invalidate() }
    public func close() async { await pool.close() }

    /// `async with pool.connection(timeout=) as ws`: returned after the body, removed when it throws.
    public func withConnection<T: Sendable>(timeout: Double, _ body: @Sendable (any WebSocketConnection) async throws -> T) async throws -> T {
        try await pool.withConnection(timeout: timeout) { socket in try await body(socket.connection) }
    }
}

/// A value behind a lock that closures can share (a `Mutex` cannot be captured, being noncopyable).
public final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    public init(_ value: Value) { mutex = Mutex(value) }
    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R { try mutex.withLock { try body(&$0) } }
    public var value: Value { mutex.withLock { $0 } }
    public var current: Value { value }
}

public typealias LockedValue<Value: Sendable> = Locked<Value>
