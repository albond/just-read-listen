import Foundation

/// The kinds of small speech models the device can run. Each kind has its own set of files; the runtime knows
/// how to start each one, so any model of a known kind works, whoever published it.
public enum ModelFamily: String, Codable, CaseIterable, Sendable {
    /// Supertonic (text encoder, duration predictor, vector estimator, vocoder, voice styles): many languages.
    case supertonic
    /// VITS and Piper voices that come with their own lexicon or work on letters (model.onnx + tokens.txt).
    case vits
    /// Matcha (acoustic model + vocoder).
    case matcha
    /// Kokoro (model + voices.bin + tokens + lexicons).
    case kokoro
    /// Kitten (model + voices.bin + tokens).
    case kitten
}

/// One file of a model as published on Hugging Face.
public struct ModelFile: Sendable, Hashable, Codable {
    /// The path inside the repository, such as "vocoder.int8.onnx" or "espeak/lexicon.txt".
    public var path: String
    public var size: Int64
    /// SHA-256 of the content, for files kept in Git LFS.
    public var sha256: String?
    /// The Git blob SHA-1, for small files kept in Git itself.
    public var gitSHA1: String?

    public init(path: String, size: Int64, sha256: String? = nil, gitSHA1: String? = nil) {
        self.path = path
        self.size = size
        self.sha256 = sha256
        self.gitSHA1 = gitSHA1
    }
}

/// A voice inside a model that has several, chosen by number.
public struct ModelSpeaker: Sendable, Hashable, Codable {
    public var id: Int
    public var name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

/// Everything needed to fetch and start a model: where it is, which revision, what it is and what it speaks.
public struct ModelManifest: Sendable, Hashable, Codable, Identifiable {
    /// "owner/name@revision".
    public var id: String { "\(repo)@\(revision)" }
    /// The Hugging Face repository, "owner/name".
    public var repo: String
    /// The commit the files are taken from, so a model never changes under the user.
    public var revision: String
    public var family: ModelFamily
    public var name: String
    /// BCP 47 language tags the model speaks.
    public var languages: [String]
    public var speakers: [ModelSpeaker]
    public var files: [ModelFile]
    /// The licence of the weights, as its short name ("Apache-2.0", "OpenRAIL-M", "CC-BY-4.0", "MIT").
    public var license: String
    /// A line under the name: quality, speed, who made it.
    public var detail: String

    public var size: Int64 { files.reduce(0) { $0 + $1.size } }

    public init(repo: String, revision: String, family: ModelFamily, name: String, languages: [String], speakers: [ModelSpeaker],
                files: [ModelFile], license: String, detail: String = "") {
        self.repo = repo
        self.revision = revision
        self.family = family
        self.name = name
        self.languages = languages
        self.speakers = speakers
        self.files = files
        self.license = license
        self.detail = detail
    }
}

/// A model whose files are all on the device.
public struct InstalledModel: Sendable, Hashable, Codable, Identifiable {
    public var manifest: ModelManifest
    /// The folder holding the files at their repository paths.
    public var folder: URL
    /// Seconds of speech made per second of work on this device, measured after the download; nil until measured.
    /// Above 1 the model keeps up with reading.
    public var speed: Double?

    public var id: String { manifest.id }

    public init(manifest: ModelManifest, folder: URL, speed: Double? = nil) {
        self.manifest = manifest
        self.folder = folder
        self.speed = speed
    }

    public func url(_ path: String) -> URL { folder.appending(path: path) }

    /// The voices of the model as the app lists them: one per speaker, or one for the model.
    public var voices: [VoiceInfo] {
        let speakers = manifest.speakers.isEmpty ? [ModelSpeaker(id: 0, name: manifest.name)] : manifest.speakers
        return speakers.map { speaker in
            VoiceInfo(engine: .local, voiceID: "\(manifest.id)#\(speaker.id)",
                      name: manifest.speakers.count > 1 ? "\(manifest.name) \(speaker.name)" : manifest.name,
                      languages: manifest.languages, model: manifest.family.rawValue)
        }
    }
}

/// Speech made on the device. The app's local engine conforms; it lives in its own package with the runtime.
public protocol LocalSynthesizing: Sendable {
    /// Says `text` with a model's speaker. `speed` 1 is the model's natural pace.
    func synthesize(text: String, language: String, speaker: Int, model: InstalledModel) async throws -> SpeechClip
    /// Lets go of a loaded model to free memory.
    func unload() async
}
