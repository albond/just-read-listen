// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/utils/audio.py (AudioByteStream).

import Foundation

/// A piece of 16-bit PCM: upstream's `rtc.AudioFrame`, without the native buffer.
public struct AudioFrame: Sendable, Hashable {
    public var data: Data
    public var sampleRate: Int
    public var numChannels: Int
    public var samplesPerChannel: Int

    public init(data: Data, sampleRate: Int, numChannels: Int, samplesPerChannel: Int) {
        self.data = data
        self.sampleRate = sampleRate
        self.numChannels = numChannels
        self.samplesPerChannel = samplesPerChannel
    }

    /// Seconds.
    public var duration: Double { Double(samplesPerChannel) / Double(sampleRate) }
}

/// `AudioByteStream`: bytes of any size in, frames of a fixed size out. With `progressive`, the first frame is
/// 20 ms and each next one doubles until the target size.
public struct AudioByteStream: Sendable {
    static let minProgressiveMS = 20

    public let sampleRate: Int
    public let numChannels: Int
    private let bytesPerSample: Int
    private let targetBytesPerFrame: Int
    private let initialBytesPerFrame: Int
    private var currentBytesPerFrame: Int
    private var buffer = Data()

    /// `samplesPerChannel` defaults to `sample_rate // 10` (100 ms).
    public init(sampleRate: Int, numChannels: Int, samplesPerChannel: Int? = nil, progressive: Bool = false) {
        self.sampleRate = sampleRate
        self.numChannels = numChannels
        let samples = samplesPerChannel ?? sampleRate / 10
        bytesPerSample = numChannels * MemoryLayout<Int16>.size
        targetBytesPerFrame = samples * bytesPerSample
        if progressive {
            let minSamples = max(1, sampleRate * Self.minProgressiveMS / 1000)
            initialBytesPerFrame = min(minSamples * bytesPerSample, targetBytesPerFrame)
        } else {
            initialBytesPerFrame = targetBytesPerFrame
        }
        currentBytesPerFrame = initialBytesPerFrame
    }

    private func frame(_ data: Data) -> AudioFrame {
        AudioFrame(data: data, sampleRate: sampleRate, numChannels: numChannels, samplesPerChannel: data.count / bytesPerSample)
    }

    /// `push(data)` / `write(data)`.
    public mutating func push(_ data: Data) -> [AudioFrame] {
        buffer.append(data)
        var frames: [AudioFrame] = []
        var cursor = buffer.startIndex
        while buffer.endIndex - cursor >= currentBytesPerFrame {
            let next = cursor + currentBytesPerFrame
            let frameData = Data(buffer[cursor..<next])
            cursor = next
            frames.append(frame(frameData))
            // double toward the target frame size
            if currentBytesPerFrame < targetBytesPerFrame {
                currentBytesPerFrame = min(currentBytesPerFrame * 2, targetBytesPerFrame)
            }
        }
        if cursor == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
        } else if cursor > buffer.startIndex {
            buffer = Data(buffer[cursor...])
        }
        return frames
    }

    /// Seconds of audio waiting for the next frame.
    public var bufferedDuration: Double { Double(buffer.count) / Double(bytesPerSample) / Double(sampleRate) }

    /// Gives out the complete samples buffered and keeps a trailing partial sample for the next push.
    public mutating func flush() -> [AudioFrame] {
        if buffer.isEmpty { return [] }
        let remainder = buffer.count % bytesPerSample
        let complete = buffer.count - remainder
        if complete == 0 { return [] }
        let frames = [frame(Data(buffer.prefix(complete)))]
        buffer = Data(buffer.dropFirst(complete))
        return frames
    }

    /// Small frames again, keeping what is buffered.
    public mutating func resetProgressive() { currentBytesPerFrame = initialBytesPerFrame }

    /// Drops what is buffered and starts with small frames again.
    public mutating func clear() {
        buffer.removeAll()
        resetProgressive()
    }
}
