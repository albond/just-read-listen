import Foundation
import Synchronization

/// A piece of one part's speech as it is made: raw samples to play at once, then the whole clip.
public enum SpeechPiece: Sendable {
    /// Raw 16-bit little-endian samples, whole frames only.
    case pcm(Data, sampleRate: Int, channels: Int)
    /// The whole clip, with its word times: the last piece. When samples came before it, it holds the same audio.
    case clip(SpeechClip)
}

/// One part's speech while it is being made, kept so it can be played from its start whenever its turn comes.
/// `pieces()` hands out what is kept and then follows what comes. Not from LiveKit.
public final class LiveSpeech: Sendable {
    public typealias Make = @Sendable (_ emit: @escaping @Sendable (SpeechPiece) -> Void) async throws -> Void

    private struct State {
        var pieces: [SpeechPiece] = []
        var end: Result<Void, any Error>?
        var followers: [Int: AsyncThrowingStream<SpeechPiece, Error>.Continuation] = [:]
        var next = 0
    }

    private let state = Mutex(State())
    private let task = Mutex<Task<Void, Never>?>(nil)

    /// Starts making the speech with `make`, which gives its pieces to `emit` and ends with the whole clip.
    public init(_ make: @escaping Make) {
        let started = Task { [weak self] in
            let emit: @Sendable (SpeechPiece) -> Void = { [weak self] piece in self?.add(piece) }
            do {
                try await make(emit)
                self?.end(.success(()))
            } catch {
                self?.end(.failure(error))
            }
        }
        task.withLock { $0 = started }
    }

    /// Speech already whole.
    public convenience init(clip: SpeechClip) {
        self.init { emit in emit(.clip(clip)) }
    }

    deinit { task.withLock { $0?.cancel() } }

    /// Pieces are handed on under the lock, so every follower gets them in the order they were made.
    private func add(_ piece: SpeechPiece) {
        state.withLock { s in
            guard s.end == nil else { return }
            // Every piece is kept, samples too: a part whose speech was made before its turn is played by a
            // later follower, which must get the samples first or it would only see the clip.
            s.pieces.append(piece)
            for follower in s.followers.values { follower.yield(piece) }
        }
    }

    private func end(_ result: Result<Void, any Error>) {
        // Followers are finished outside the lock, as finishing runs their termination, which takes it.
        let (followers, ending) = state.withLock { s -> ([AsyncThrowingStream<SpeechPiece, Error>.Continuation], Result<Void, any Error>?) in
            guard s.end == nil else { return ([], nil) }
            // speech that ended without its whole clip did not end well
            if case .success = result, !s.pieces.contains(where: { if case .clip = $0 { true } else { false } }) {
                s.end = .failure(EngineError.badResponse("The speech ended before it was whole."))
            } else {
                s.end = result
            }
            defer { s.followers = [:] }
            return (Array(s.followers.values), s.end)
        }
        for follower in followers { Self.finish(follower, ending) }
    }

    private static func finish(_ follower: AsyncThrowingStream<SpeechPiece, Error>.Continuation, _ end: Result<Void, any Error>?) {
        switch end {
        case .failure(let error): follower.finish(throwing: error)
        default: follower.finish()
        }
    }

    /// Every piece from the start, then the ones still to come; ends after the whole clip or with the error.
    public func pieces() -> AsyncThrowingStream<SpeechPiece, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SpeechPiece.self)
        let id = state.withLock { s -> Int in
            let id = s.next
            s.next += 1
            return id
        }
        // A follower keeps the speech alive until it stops following, so speech nobody else holds still plays.
        // The lock is taken in a task of its own: a cancelled follower ends its stream while the runtime holds that
        // task's lock, and `add` yielding to it under `state` waits for the same task lock, so taking `state` here
        // would deadlock the two. Pieces yielded to an ended stream meanwhile are dropped.
        continuation.onTermination = { _ in Task { _ = self.state.withLock { $0.followers.removeValue(forKey: id) } } }
        // What was kept goes first, under the lock, so a piece made meanwhile comes after it.
        let end = state.withLock { s -> Result<Void, any Error>? in
            for piece in s.pieces { continuation.yield(piece) }
            if s.end == nil { s.followers[id] = continuation }
            return s.end
        }
        if let end { Self.finish(continuation, end) }
        return stream
    }

    /// The whole clip, once it is made.
    public var clip: SpeechClip {
        get async throws {
            for try await piece in pieces() {
                if case .clip(let clip) = piece { return clip }
            }
            throw EngineError.badResponse("The speech ended before it was whole.")
        }
    }

    /// Stops making the speech.
    public func cancel() {
        task.withLock { $0?.cancel() }
    }
}

/// Raw 16-bit samples from a stream, cut into whole frames: a piece may end in the middle of a sample, and the
/// rest of it starts the next piece. A WAV header at the very start is skipped. Not from LiveKit.
public struct PCMFramer: Sendable {
    public let channels: Int
    private var pending = Data()
    private var started = false

    public init(channels: Int) {
        self.channels = max(1, channels)
    }

    /// The whole frames of this piece and the bytes held from before; empty when none is whole yet.
    public mutating func push(_ data: Data) -> Data {
        pending.append(data)
        var cursor = pending.startIndex
        if !started {
            // a header may be split across pieces too: wait until it is all here
            if pending.count < 12 { return Data() }
            if Audio.WAVHeader.isRIFF(pending) {
                guard let start = Self.dataStart(pending) else { return Data() }
                cursor = pending.startIndex + start
            }
            started = true
        }
        let available = pending.endIndex - cursor
        let frame = 2 * channels
        let whole = available - available % frame
        guard whole > 0 else {
            if cursor > pending.startIndex {
                pending = cursor < pending.endIndex ? Data(pending[cursor...]) : Data()
            }
            return Data()
        }
        let out = Data(pending[cursor..<(cursor + whole)])
        let tail = cursor + whole
        if tail == pending.endIndex {
            pending.removeAll(keepingCapacity: true)
        } else {
            pending = Data(pending[tail...])
        }
        return out
    }

    /// What is left at the end: samples too short for a header check. A broken last frame is dropped.
    public mutating func finish() -> Data {
        started = true
        return push(Data())
    }

    /// Where the samples of a WAV start: after the "data" chunk's header.
    static func dataStart(_ data: Data) -> Int? {
        Audio.WAVHeader.dataStart(data)
    }
}

public extension LiveSpeech {
    /// Hands on a segment's raw samples from a session's events as whole frames, and returns its whole clip once
    /// it is finished. Audio that is not raw samples is not handed on: it is played from the whole clip.
    static func forward(_ events: AsyncThrowingStream<SpeechEvent, Error>,
                        emit: @Sendable (SpeechPiece) -> Void) async throws -> SpeechClip {
        var framer: PCMFramer?
        for try await event in events {
            switch event {
            case .audio(_, let data, .pcm16(let rate, let channels)):
                if framer == nil { framer = PCMFramer(channels: channels) }
                let frames = framer?.push(data) ?? Data()
                if !frames.isEmpty { emit(.pcm(frames, sampleRate: rate, channels: channels)) }
            case .finished(_, let clip):
                return clip
            default:
                continue
            }
        }
        throw SessionHub.Ended()
    }
}
