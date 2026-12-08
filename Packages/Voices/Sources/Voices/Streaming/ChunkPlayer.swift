import Accelerate
import AVFoundation
import Foundation

/// Where raw samples are played as they arrive: an audio engine in the app, a recorder in tests.
@MainActor
public protocol PCMOutput: AnyObject, Sendable {
    /// Monotonically increasing token incremented on each `begin` and `stop` so stale cancellations do not stop a newer part.
    var playbackGeneration: UInt64 { get }
    /// Gets ready for samples of this form, before the first of a part.
    func begin(sampleRate: Int, channels: Int) throws
    /// Plays these whole frames of 16-bit little-endian samples after the ones before.
    func schedule(_ samples: Data)
    /// No more samples come for this part; `done` runs on the main actor once all of them have been played.
    func endOfInput(_ done: @escaping @MainActor () -> Void)
    func play()
    func pause()
    /// Stops at once and drops what was not played yet.
    func stop()
    /// Stops only if `generation` is still the active playback generation.
    func stop(generation: UInt64)
    /// Playback speed, 0.5 to 3.
    var rate: Float { get set }
    /// Seconds of this part played so far.
    var currentTime: TimeInterval { get }
    /// Why the part being played ended before its sound was over: `PCMOutputInterrupted` when the audio route
    /// or format changed, or the error the output could not start with. Cleared by `begin` and `stop`.
    var failure: (any Error)? { get }
}

/// The output's form changed mid-part (a new route or sample rate), so what was not played yet was lost; the part
/// can be played again from its start.
public struct PCMOutputInterrupted: Error, Sendable {
    public init() {}
}

public extension PCMOutput {
    var playbackGeneration: UInt64 { 0 }
    var failure: (any Error)? { nil }

    func stop(generation: UInt64) {
        if playbackGeneration == generation {
            stop()
        }
    }
}

/// Plays one part's speech as it streams: the first piece of samples starts the sound, the next ones follow in
/// order, and the whole clip at the end gives the words' times. Speech that comes whole (cached, encoded) is not
/// played here: `play` says so and the caller plays the clip its own way. Not from LiveKit.
@MainActor
public final class ChunkPlayer {
    public enum Outcome: Sendable {
        /// The speech came whole, with no samples before it: play it as a clip.
        case whole(SpeechClip)
        /// The speech streamed and was played here to its end.
        case streamed(SpeechClip)
    }

    public let output: any PCMOutput
    /// The first samples of a part were handed to the output and the sound started.
    public var onFirstSound: () -> Void = {}
    /// The part's whole clip is in, while its sound may still be playing: its word times.
    public var onClip: (SpeechClip) -> Void = { _ in }
    private var paused = false

    public init(output: any PCMOutput) {
        self.output = output
    }

    /// Plays the pieces of one part. Returns once its sound is over, or at once with the clip when it came whole.
    /// A cancelled task stops the sound and throws `CancellationError`.
    public func play(_ pieces: AsyncThrowingStream<SpeechPiece, Error>) async throws -> Outcome {
        var activeGeneration: UInt64?
        do {
            for try await piece in pieces {
                try Task.checkCancellation()
                switch piece {
                case .pcm(let samples, let rate, let channels):
                    if activeGeneration == nil {
                        try output.begin(sampleRate: rate, channels: channels)
                        activeGeneration = output.playbackGeneration
                        output.schedule(samples)
                        if !paused { output.play() }
                        onFirstSound()
                    } else {
                        output.schedule(samples)
                    }
                    // the sound is gone already: no need to wait for the rest
                    if let failure = output.failure { throw failure }
                case .clip(let clip):
                    guard let generation = activeGeneration else { return .whole(clip) }
                    onClip(clip)
                    try await drained(generation: generation)
                    // an output that ended the part early did not play it to its end
                    if let failure = output.failure { throw failure }
                    return .streamed(clip)
                }
            }
            throw EngineError.badResponse("The speech ended before it was whole.")
        } catch {
            if let generation = activeGeneration { output.stop(generation: generation) }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// Waits until the output has played what it was given.
    private func drained(generation: UInt64) async throws {
        let output = output
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard output.playbackGeneration == generation, output.failure == nil else {
                    continuation.resume()
                    return
                }
                output.endOfInput { continuation.resume() }
            }
        } onCancel: {
            // stopping makes the output call its `done` at once, unless a newer part already took over
            Task { @MainActor in output.stop(generation: generation) }
        }
        try Task.checkCancellation()
    }

    public func pause() {
        paused = true
        output.pause()
    }

    public func resume() {
        paused = false
        output.play()
    }
}

/// Plays raw samples through `AVAudioEngine`: a player node schedules each piece as a buffer as soon as it is
/// decoded, and a time-pitch unit sets the speed without changing the voice. One engine is kept for every part;
/// it is stopped while nothing plays.
@MainActor
public final class EnginePCMOutput: PCMOutput {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let speed = AVAudioUnitTimePitch()
    private var format: AVAudioFormat?
    private var channels = 1
    /// Buffers scheduled and not yet played, and what runs when they are all played after the input ended.
    private var pending = 0
    private var done: (@MainActor () -> Void)?
    /// Counts parts, so a buffer or cancellation of a stopped part does not affect the next one.
    private var part: UInt64 = 0
    /// Seconds of this part's sound scheduled so far, and the player time that passed with nothing to play: when
    /// samples come slower than they are played, the player's clock runs on through the gap, so the next piece
    /// starts that much later on it.
    private var scheduledTime: TimeInterval = 0
    private var starvedTime: TimeInterval = 0
    public private(set) var failure: (any Error)?
    nonisolated(unsafe) private var configurationObserver: (any NSObjectProtocol)?

    public init() {
        engine.attach(node)
        engine.attach(speed)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange()
            }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    public var playbackGeneration: UInt64 { part }

    public var rate: Float = 1 { didSet { speed.rate = min(max(rate, 1 / 32), 32) } }

    public func begin(sampleRate: Int, channels: Int) throws {
        stop()
        part &+= 1
        guard sampleRate > 0 else {
            throw EngineError.badResponse("The audio sample rate is invalid.")
        }
        self.channels = max(1, channels)
        let wanted = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate),
                                   channels: AVAudioChannelCount(self.channels), interleaved: false)
        guard let wanted else { throw EngineError.badResponse("The audio form is not supported.") }
        guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw EngineError.badResponse("No audio output is available.")
        }
        if format != wanted {
            engine.disconnectNodeOutput(node)
            engine.disconnectNodeOutput(speed)
            engine.connect(node, to: speed, format: wanted)
            engine.connect(speed, to: engine.mainMixerNode, format: wanted)
            format = wanted
        }
        speed.rate = min(max(rate, 1 / 32), 32)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    public func schedule(_ samples: Data) {
        guard let format, let buffer = Self.buffer(samples, format: format, channels: channels) else { return }
        // everything given so far was played: this piece starts now, after a gap the clock ran through
        let now = playerTime
        if now - starvedTime > scheduledTime { starvedTime = now - scheduledTime }
        scheduledTime += Double(buffer.frameLength) / format.sampleRate
        pending += 1
        let mine = part
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.played(part: mine) }
        }
    }

    private func played(part mine: UInt64) {
        guard mine == part else { return }
        pending = max(0, pending - 1)
        if pending == 0, let done {
            self.done = nil
            done()
        }
    }

    /// The engine stopped and its connections may no longer fit the hardware: the part is reported as interrupted,
    /// so its player can play it again, and the next `begin` connects the nodes anew.
    private func handleConfigurationChange() {
        part &+= 1
        pending = 0
        format = nil
        failure = PCMOutputInterrupted()
        if let done {
            self.done = nil
            done()
        }
    }

    public func endOfInput(_ done: @escaping @MainActor () -> Void) {
        if pending == 0 {
            done()
        } else {
            self.done = done
        }
    }

    public func play() {
        guard format != nil else { return }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                // nothing would ever play: end the part with the error instead of waiting for it
                failure = error
                if let done {
                    self.done = nil
                    done()
                }
                return
            }
        }
        node.play()
    }

    public func pause() { node.pause() }

    public func stop() {
        part &+= 1
        pending = 0
        scheduledTime = 0
        starvedTime = 0
        failure = nil
        node.stop()
        if engine.isRunning { engine.pause() }
        if let done {
            self.done = nil
            done()
        }
    }

    /// Seconds of this part's own sound played: the player's clock without the gaps it ran through, and never
    /// past what was scheduled.
    public var currentTime: TimeInterval {
        min(max(0, playerTime - starvedTime), scheduledTime)
    }

    /// The player's clock since it started playing this part, gaps included.
    private var playerTime: TimeInterval {
        guard let last = node.lastRenderTime, let time = node.playerTime(forNodeTime: last), time.sampleRate > 0 else { return 0 }
        return max(0, Double(time.sampleTime) / time.sampleRate)
    }

    /// 16-bit little-endian samples as a buffer of floats, one channel after another.
    static func buffer(_ samples: Data, format: AVAudioFormat, channels: Int) -> AVAudioPCMBuffer? {
        let frames = samples.count / (2 * channels)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        let totalSamples = frames * channels
        samples.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            #if _endian(little)
            var scale: Float = 32768.0
            let length = vDSP_Length(frames)
            let convert = { (source: UnsafePointer<Int16>) in
                if channels == 1 {
                    vDSP_vflt16(source, 1, out[0], 1, length)
                    vDSP_vsdiv(out[0], 1, &scale, out[0], 1, length)
                } else {
                    let stride = vDSP_Stride(channels)
                    for channel in 0..<channels {
                        vDSP_vflt16(source.advanced(by: channel), stride, out[channel], 1, length)
                        vDSP_vsdiv(out[channel], 1, &scale, out[channel], 1, length)
                    }
                }
            }
            if Int(bitPattern: base) & 1 == 0 {
                convert(base.assumingMemoryBound(to: Int16.self))
            } else {
                var aligned = [Int16](repeating: 0, count: totalSamples)
                aligned.withUnsafeMutableBytes { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: totalSamples * 2))
                }
                aligned.withUnsafeBufferPointer { ptr in
                    if let alignedBase = ptr.baseAddress { convert(alignedBase) }
                }
            }
            #else
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let value = raw.loadUnaligned(fromByteOffset: 2 * (frame * channels + channel), as: Int16.self)
                    out[channel][frame] = Float(Int16(littleEndian: value)) / 32768
                }
            }
            #endif
        }
        return buffer
    }
}
