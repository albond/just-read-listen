import Foundation

/// Keeps one open speech session per voice and hands each segment's finished clip to the one waiting for it. Not from LiveKit.
public actor SessionHub {
    public typealias Open = @Sendable () async throws -> any SpeechSession
    public typealias Store = @Sendable (SynthesisRequest, SpeechClip) async -> Void

    private final class Entry {
        let session: any SpeechSession
        var reader: Task<Void, Never>?
        var waiting: [String: CheckedContinuation<SpeechClip, Error>] = [:]
        /// The ones following a segment's audio as it comes, by segment.
        var listeners: [String: AsyncThrowingStream<SpeechEvent, Error>.Continuation] = [:]
        var requests: [String: SynthesisRequest] = [:]
        /// The voice that said a segment, when it is not the one asked for.
        var spoken: [String: VoiceInfo] = [:]
        /// The last push, so pushes reach the session in the order the segments were asked for.
        var lastPush: Task<Void, Never>?
        var lastUse: Date
        var ended = false

        init(session: any SpeechSession, now: Date) {
            self.session = session
            lastUse = now
        }

        /// Somebody still waits for the segment, for its clip or for its audio.
        func wanted(_ id: String) -> Bool { waiting[id] != nil || listeners[id] != nil }

        var idle: Bool { waiting.isEmpty && listeners.isEmpty }
    }

    /// The session ended before the segment was finished.
    public struct Ended: Error, Sendable, CustomStringConvertible {
        public var description: String { "The speech session ended before the sentence was said." }
    }

    private final class Opening {
        let task: Task<any SpeechSession, Error>
        var cancelled = false
        var closedSession = false
        var installed: Entry?

        init(task: Task<any SpeechSession, Error>) {
            self.task = task
        }
    }

    private var entries: [String: Entry] = [:]
    /// Sessions being opened, so two segments at once do not open two.
    private var opening: [String: Opening] = [:]
    private let store: Store?
    private let idleLimit: Double
    private let clock: @Sendable () -> Date
    private var sweeper: Task<Void, Never>?

    public init(idleLimit: Double = 60, store: Store? = nil, clock: @escaping @Sendable () -> Date = Date.init) {
        self.idleLimit = idleLimit
        self.store = store
        self.clock = clock
    }

    /// The clip of one segment, said by the session kept under `key`, opened with `open` when there is none.
    public func clip(for segment: TextSegment, key: String, open: @escaping Open) async throws -> SpeechClip {
        let entry = try await entry(key, open: open)
        entry.lastUse = clock()
        let id = segment.id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SpeechClip, Error>) in
                guard !entry.ended else {
                    continuation.resume(throwing: Ended())
                    return
                }
                guard entry.waiting[id] == nil, entry.listeners[id] == nil else {
                    continuation.resume(throwing: EngineError.badResponse("Duplicate segment id: \(id)"))
                    return
                }
                entry.requests[id] = segment.request
                entry.waiting[id] = continuation
                let previous = entry.lastPush
                entry.lastPush = Task {
                    await previous?.value
                    await self.send(segment, to: entry, key: key)
                }
            }
        } onCancel: {
            Task { await self.giveUp(id, key: key) }
        }
    }

    /// The events of one segment as they come: its audio pieces and words, then `finished` with the whole clip,
    /// after which the stream ends. Said by the session kept under `key` like `clip(for:key:open:)`, so the clip
    /// is kept in the same way; a player can start on the first piece instead of waiting for the whole clip.
    /// Ending the stream early gives the segment up, as a cancelled `clip` does.
    public nonisolated func events(for segment: TextSegment, key: String, open: @escaping Open) -> AsyncThrowingStream<SpeechEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SpeechEvent.self)
        let id = segment.id
        let task = Task { await self.follow(segment, key: key, open: open, continuation: continuation) }
        continuation.onTermination = { reason in
            guard case .cancelled = reason else { return }
            task.cancel()
            Task { await self.giveUp(id, key: key) }
        }
        return stream
    }

    private func follow(_ segment: TextSegment, key: String, open: @escaping Open,
                        continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation) async {
        let entry: Entry
        do {
            entry = try await self.entry(key, open: open)
        } catch {
            continuation.finish(throwing: error)
            return
        }
        guard !Task.isCancelled else {
            continuation.finish(throwing: CancellationError())
            return
        }
        guard !entry.ended else {
            continuation.finish(throwing: Ended())
            return
        }
        let id = segment.id
        guard entry.waiting[id] == nil, entry.listeners[id] == nil else {
            continuation.finish(throwing: EngineError.badResponse("Duplicate segment id: \(id)"))
            return
        }
        entry.lastUse = clock()
        entry.requests[id] = segment.request
        entry.listeners[id] = continuation
        let previous = entry.lastPush
        entry.lastPush = Task {
            await previous?.value
            await self.send(segment, to: entry, key: key)
        }
    }

    /// Opens the session for `key` ahead of time, so the first sentence does not wait for it.
    public func prepare(key: String, open: @escaping Open) async {
        _ = try? await entry(key, open: open)
    }

    /// Closes the session kept under `key`.
    public func close(_ key: String) async {
        let inFlight = opening.removeValue(forKey: key)
        inFlight?.cancelled = true
        inFlight?.task.cancel()
        if let entry = entries.removeValue(forKey: key) {
            await end(entry, error: CancellationError())
        }
        if let inFlight, let session = try? await inFlight.task.value, !inFlight.closedSession {
            inFlight.closedSession = true
            await session.close()
        }
    }

    /// Closes every session whose key starts with `prefix`, or all of them.
    public func closeAll(prefix: String = "") async {
        let openingKeys = opening.keys.filter { $0.hasPrefix(prefix) }
        var inFlight: [Opening] = []
        for key in openingKeys {
            if let op = opening.removeValue(forKey: key) {
                op.cancelled = true
                op.task.cancel()
                inFlight.append(op)
            }
        }
        let openEntryKeys = entries.keys.filter { $0.hasPrefix(prefix) }
        for key in openEntryKeys {
            if let entry = entries.removeValue(forKey: key) {
                await end(entry, error: CancellationError())
            }
        }
        for op in inFlight {
            if let session = try? await op.task.value, !op.closedSession {
                op.closedSession = true
                await session.close()
            }
        }
    }

    /// Closes the sessions nobody used for `idleLimit` seconds and nobody waits on.
    public func sweep() async {
        let now = clock()
        for (key, entry) in entries where entry.idle && now.timeIntervalSince(entry.lastUse) >= idleLimit {
            entries[key] = nil
            await end(entry, error: CancellationError())
        }
    }

    public var openKeys: [String] { Array(entries.keys) }

    // MARK: Inside

    private func entry(_ key: String, open: @escaping Open) async throws -> Entry {
        await sweep()
        if let known = entries[key] { return known }
        let op: Opening
        if let running = opening[key] {
            op = running
        } else {
            let created = Opening(task: Task { try await open() })
            opening[key] = created
            op = created
        }
        let session: any SpeechSession
        do {
            session = try await op.task.value
        } catch {
            if opening[key] === op { opening[key] = nil }
            throw error
        }
        if opening[key] === op { opening[key] = nil }
        if op.cancelled {
            if !op.closedSession {
                op.closedSession = true
                await session.close()
            }
            throw CancellationError()
        }
        // Another segment waited on the same opening and installed the session first.
        if let installed = op.installed { return installed }
        if let made = entries[key] {
            if !op.closedSession {
                op.closedSession = true
                await session.close()
            }
            op.installed = made
            return made
        }
        let entry = Entry(session: session, now: clock())
        op.installed = entry
        entries[key] = entry
        entry.reader = Task { await self.read(entry, key: key) }
        startSweeping()
        return entry
    }

    /// Looks for idle sessions every `idleLimit` seconds while there are any.
    private func startSweeping() {
        guard sweeper == nil else { return }
        let limit = idleLimit
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(max(1, limit)))
                guard let self, await self.sweptAndOpen() else { return }
            }
        }
    }

    /// Sweeps; false once no session is left, and the sweeping stops.
    private func sweptAndOpen() async -> Bool {
        await sweep()
        if entries.isEmpty {
            sweeper = nil
            return false
        }
        return true
    }

    private func send(_ segment: TextSegment, to entry: Entry, key: String) async {
        // the asker gave up before it was sent
        guard entry.wanted(segment.id) else {
            entry.requests[segment.id] = nil
            return
        }
        do {
            try await entry.session.push(segment)
        } catch {
            fail(segment.id, in: entry, error: error)
        }
    }

    private func read(_ entry: Entry, key: String) async {
        var failure: any Error = Ended()
        do {
            for try await event in entry.session.events {
                switch event {
                case .spokenBy(let id, let voice):
                    entry.spoken[id] = voice
                    entry.listeners[id]?.yield(event)
                case .finished(let id, let clip):
                    var request = entry.requests.removeValue(forKey: id)
                    if let voice = entry.spoken.removeValue(forKey: id) ?? clip.spokenBy { request?.voice = voice }
                    if let request, let store, !clip.audio.isEmpty { await store(request, clip) }
                    entry.waiting.removeValue(forKey: id)?.resume(returning: clip)
                    if let listener = entry.listeners.removeValue(forKey: id) {
                        listener.yield(event)
                        listener.finish()
                    }
                case .started(let id), .audio(let id, _, _), .words(let id, _):
                    entry.listeners[id]?.yield(event)
                }
            }
        } catch {
            failure = error
        }
        if entries[key] === entry { entries[key] = nil }
        await end(entry, error: failure)
    }

    private func fail(_ id: String, in entry: Entry, error: any Error) {
        entry.requests[id] = nil
        entry.spoken[id] = nil
        entry.waiting.removeValue(forKey: id)?.resume(throwing: error)
        entry.listeners.removeValue(forKey: id)?.finish(throwing: error)
    }

    private func giveUp(_ id: String, key: String) async {
        guard let entry = entries[key] else { return }
        entry.waiting.removeValue(forKey: id)?.resume(throwing: CancellationError())
        entry.listeners.removeValue(forKey: id)?.finish(throwing: CancellationError())
        // A segment not begun yet is dropped; one begun goes on, and its request stays so the clip is kept.
        if await entry.session.cancel(segmentID: id) {
            entry.requests[id] = nil
            entry.spoken[id] = nil
        }
    }

    private func end(_ entry: Entry, error: any Error) async {
        entry.ended = true
        let waiting = entry.waiting
        let listeners = entry.listeners
        entry.waiting = [:]
        entry.listeners = [:]
        entry.requests = [:]
        entry.spoken = [:]
        for continuation in waiting.values { continuation.resume(throwing: error) }
        for listener in listeners.values { listener.finish(throwing: error) }
        entry.reader?.cancel()
        entry.lastPush?.cancel()
        await entry.session.close()
    }
}
