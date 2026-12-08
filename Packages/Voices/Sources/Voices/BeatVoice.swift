#if DEBUG
import Foundation

/// A real audio clip per phrase for accelerated listening runs. The silent tail belongs to the clip so
/// playback stays active even when the beat is shorter than the requested phrase time.
public struct BeatVoice: Sendable {
    public static let voice = VoiceInfo(engine: .local, voiceID: "test-beat", name: "Test beat", languages: [])
    public let clip: SpeechClip

    public init?(arguments: [String]) {
        guard arguments.contains("-testBeatVoice") else { return nil }
        func setting(_ flag: String, default fallback: Double, range: ClosedRange<Double>) -> Double {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1),
                  let value = Double(arguments[index + 1]), value.isFinite else { return fallback }
            return min(max(value, range.lowerBound), range.upperBound)
        }
        let phraseMS = setting("-testPhraseMS", default: 100, range: 30...5000)
        let beatMS = min(phraseMS, setting("-testBeatMS", default: 45, range: 20...500))
        let frequency = setting("-testBeatHz", default: 90, range: 45...180)
        let level = setting("-testBeatLevel", default: 0.04, range: 0.001...0.15)
        let rate = 24_000
        let beatFrames = Int(beatMS * Double(rate) / 1000)
        var samples = [Float](repeating: 0, count: Int(phraseMS * Double(rate) / 1000))
        for frame in 0..<beatFrames {
            let envelope = sin(.pi * Double(frame) / Double(beatFrames - 1))
            let tone = sin(2 * .pi * frequency * Double(frame) / Double(rate))
            samples[frame] = Float(level * envelope * envelope * tone)
        }
        clip = SpeechClip(audio: Audio.wav(samples: samples, sampleRate: rate), format: "wav")
    }
}
#endif
