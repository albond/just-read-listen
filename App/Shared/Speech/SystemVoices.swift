import AVFoundation
import Observation
import Voices

/// The system's voices, read once away from the main thread and kept, and read again when the system's list changes.
@Observable
final class SystemVoices {
    static let shared = SystemVoices()

    /// The voices as plain values; nil until the first read ends.
    private(set) var list: [SystemVoice]?
    @ObservationIgnored private var byID: [String: AVSpeechSynthesisVoice] = [:]
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var changes: (any NSObjectProtocol)?

    private init() {
        changes = NotificationCenter.default.addObserver(forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        }
    }

    /// Starts reading the list unless it is here or being read.
    func load() {
        if list == nil, reading == nil { read() }
    }

    /// The list, waiting for the first read to end.
    @discardableResult
    func loaded() async -> [SystemVoice] {
        load()
        while list == nil, let reading { await reading.value }
        return list ?? []
    }

    /// The system's voice for an identifier from `list`.
    func voice(id: String) -> AVSpeechSynthesisVoice? { byID[id] }

    private func read() {
        generation += 1
        let mine = generation
        reading = Task {
            let voices = await Task.detached(priority: .userInitiated) { AVSpeechSynthesisVoice.speechVoices() }.value
            // A newer read, started because the list changed meanwhile, has the last word.
            guard mine == generation else { return }
            byID = Dictionary(voices.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
            list = voices.map {
                SystemVoice(id: $0.identifier, name: $0.name, language: $0.language, quality: $0.quality.rawValue,
                            novelty: $0.voiceTraits.contains(.isNoveltyVoice))
            }
            reading = nil
        }
    }
}
