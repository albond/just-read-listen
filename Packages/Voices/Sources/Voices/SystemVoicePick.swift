import Foundation

/// One of the system's voices as the choice of a voice sees it: Apple's `AVSpeechSynthesisVoice` in plain values, so
/// the choice can be made, and tested, without the system's list.
public struct SystemVoice: Sendable, Hashable {
    public var id: String
    public var name: String
    /// The voice's language tag, such as `uk-UA`.
    public var language: String
    /// Higher sounds better (the system's quality: default 1, enhanced 2, premium 3).
    public var quality: Int
    /// A novelty voice (whispering, robots, bells): not for reading a book.
    public var novelty: Bool

    public init(id: String, name: String, language: String, quality: Int, novelty: Bool = false) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
        self.novelty = novelty
    }
}

/// Which of the system's voices reads a language.
public enum SystemVoicePick {
    /// What reading in a language is to use.
    public enum Choice: Equatable, Sendable {
        /// The system's list is not read yet: reading waits for it rather than take a voice of another language.
        case waiting
        case voice(SystemVoice)
        /// No voice in the list speaks the language: the system's own voice for the language, when it has one.
        case languageDefault
    }

    /// The voices that speak a language, the best sounding first, then by name; novelty voices are left out.
    public static func speaking(_ language: String, among voices: [SystemVoice]) -> [SystemVoice] {
        let code = language.lowercased()
        let base = LanguageTag.base(code)
        return voices
            .filter { voice in
                let tag = voice.language.lowercased()
                return (tag == code || tag.hasPrefix(base + "-") || tag == base) && !voice.novelty
            }
            .sorted { $0.quality != $1.quality ? $0.quality > $1.quality : $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// The voice to read a language with: the one chosen (`chosen`, an identifier) when it speaks the language;
    /// otherwise the system's own voice for the language (`systemDefault`, asked only when the list is there) unless a
    /// better one is there; otherwise the best one of the reader's region, then the best one. `voices` is nil while
    /// the system's list is still being read.
    public static func choose(language: String, chosen: String, systemDefault: () -> String?, region: String?,
                              among voices: [SystemVoice]?) -> Choice {
        guard let voices else { return .waiting }
        let all = speaking(language, among: voices)
        guard let best = all.first else { return .languageDefault }
        if let voice = all.first(where: { $0.id == chosen }) { return .voice(voice) }
        if let system = systemDefault(), let found = all.first(where: { $0.id == system }), found.quality >= best.quality {
            return .voice(found)
        }
        if let region, let local = all.first(where: { $0.language.hasSuffix("-" + region) && $0.quality == best.quality }) {
            return .voice(local)
        }
        return .voice(best)
    }
}
