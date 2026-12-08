import Foundation
import Voices

/// One part of a downloaded model that the runtime needs to start it.
public enum ModelPart: String, Sendable, Hashable, CaseIterable {
    /// The single network of a VITS, Kokoro or Kitten model.
    case model
    /// The acoustic network of a Matcha model.
    case acousticModel
    /// The network that turns sound features into a waveform (Matcha, Supertonic).
    case vocoder
    case durationPredictor
    case textEncoder
    case vectorEstimator
    /// Supertonic's settings file.
    case ttsJson
    /// Supertonic's table from letters to model symbols.
    case unicodeIndexer
    /// Supertonic's speaker styles.
    case voiceStyle
    /// The speakers of a Kokoro or Kitten model.
    case voices
    /// The list of symbols the model reads.
    case tokens
    /// How words are pronounced; several files are joined with commas.
    case lexicon
    /// A folder of word lists used to split Chinese text into words.
    case dictDir
    /// Rules that spell out numbers and dates before they are said; joined with commas.
    case ruleFsts
    case ruleFars
}

/// Errors from finding, starting and running a model on the device.
public enum LocalSpeechError: Error, Sendable, Hashable, LocalizedError {
    /// The model's folder could not be read.
    case unreadableFolder(String)
    /// A file the model needs is not in its folder; the value says which.
    case missingFile(ModelFamily, ModelPart)
    /// A file is there but has nothing in it, usually from a broken download.
    case emptyFile(String)
    /// The runtime could not start the model.
    case loadFailed(String)
    /// The model ran but gave no sound.
    case noAudio

    public var errorDescription: String? {
        switch self {
        case .unreadableFolder(let path):
            String(localized: "The voice's files could not be read at \(path).", bundle: .main)
        case .missingFile(let family, let part):
            String(localized: "The \(family.rawValue) voice is missing its \(part.rawValue) file. Download it again.", bundle: .main)
        case .emptyFile(let name):
            String(localized: "The voice file \(name) is empty. Download it again.", bundle: .main)
        case .loadFailed(let name):
            String(localized: "The voice \(name) could not be started.", bundle: .main)
        case .noAudio:
            String(localized: "The voice made no sound for this text.", bundle: .main)
        }
    }
}

/// The files of one downloaded model, found by their names in its folder.
public struct LocalModelFiles: Sendable, Hashable {
    public var family: ModelFamily
    /// Absolute paths by part; parts that take several files hold them joined with commas.
    public var parts: [ModelPart: String]

    public init(family: ModelFamily, parts: [ModelPart: String]) {
        self.family = family
        self.parts = parts
    }

    public subscript(part: ModelPart) -> String { parts[part] ?? "" }

    /// Looks through the folder and its subfolders for the files the family needs.
    /// Throws `missingFile` for the first required file that is not there.
    public static func find(family: ModelFamily, in folder: URL) throws -> LocalModelFiles {
        let found = try Listing(folder: folder)
        var parts: [ModelPart: String] = [:]

        func require(_ part: ModelPart, _ match: (String) -> Bool) throws {
            guard let path = found.first(where: match) else { throw LocalSpeechError.missingFile(family, part) }
            parts[part] = path
        }
        func optional(_ part: ModelPart, _ match: (String) -> Bool) {
            if let path = found.first(where: match) { parts[part] = path }
        }
        func all(_ part: ModelPart, required: Bool = false, _ match: (String) -> Bool) throws {
            let paths = found.all(where: match)
            if paths.isEmpty {
                if required { throw LocalSpeechError.missingFile(family, part) }
                return
            }
            parts[part] = paths.joined(separator: ",")
        }
        func onnx(_ prefix: String) -> (String) -> Bool { { $0.hasPrefix(prefix) && $0.hasSuffix(".onnx") } }
        let isTokens: (String) -> Bool = { $0 == "tokens.txt" }
        let isLexicon: (String) -> Bool = { $0.hasPrefix("lexicon") && $0.hasSuffix(".txt") }
        let isVoices: (String) -> Bool = { $0 == "voices.bin" }
        let isVocoderName: (String) -> Bool = { name in
            name.hasSuffix(".onnx") && ["vocos", "vocoder", "hifigan"].contains { name.contains($0) }
        }

        switch family {
        case .supertonic:
            try require(.durationPredictor, onnx("duration_predictor"))
            try require(.textEncoder, onnx("text_encoder"))
            try require(.vectorEstimator, onnx("vector_estimator"))
            try require(.vocoder, onnx("vocoder"))
            try require(.ttsJson) { $0 == "tts.json" }
            try require(.unicodeIndexer) { $0.hasPrefix("unicode_indexer") && $0.hasSuffix(".bin") }
            if let voice = found.first(where: { $0 == "voice.bin" }) {
                parts[.voiceStyle] = voice
            } else {
                try require(.voiceStyle) { $0.hasPrefix("voice") && $0.hasSuffix(".bin") }
            }
        case .vits:
            if let model = found.first(where: { $0 == "model.onnx" }) {
                parts[.model] = model
            } else {
                try require(.model) { $0.hasSuffix(".onnx") }
            }
            try require(.tokens, isTokens)
            try all(.lexicon, isLexicon)
        case .matcha:
            try require(.vocoder, isVocoderName)
            try require(.acousticModel) { $0.hasSuffix(".onnx") && !isVocoderName($0) }
            try require(.tokens, isTokens)
            try all(.lexicon, required: true, isLexicon)
        case .kokoro, .kitten:
            if let model = found.first(where: { $0 == "model.onnx" }) {
                parts[.model] = model
            } else {
                try require(.model) { $0.hasPrefix("model") && $0.hasSuffix(".onnx") }
            }
            try require(.voices, isVoices)
            try require(.tokens, isTokens)
            try all(.lexicon, required: true, isLexicon)
        }

        if family == .vits || family == .matcha || family == .kokoro {
            if let dict = found.directories.first(where: { $0.name == "dict" }) { parts[.dictDir] = dict.path }
        }
        try all(.ruleFsts) { $0.hasSuffix(".fst") }
        try all(.ruleFars) { $0.hasSuffix(".far") }
        return LocalModelFiles(family: family, parts: parts)
    }

    /// Throws `emptyFile` when a file holds nothing, so a broken download is reported instead of reaching the runtime.
    public func checkNotEmpty() throws {
        // In the order of the parts, so the same broken download always names the same file.
        for part in ModelPart.allCases where part != .dictDir {
            guard let value = parts[part] else { continue }
            for path in value.split(separator: ",").map(String.init) {
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
                if size == 0 { throw LocalSpeechError.emptyFile((path as NSString).lastPathComponent) }
            }
        }
    }
}

/// The files and folders under a model's folder, nearest first, so a file at the top wins over a copy deeper down.
private struct Listing {
    struct Entry {
        var name: String
        var path: String
        var depth: Int
    }

    var files: [Entry] = []
    var directories: [Entry] = []

    init(folder: URL) throws {
        let manager = FileManager.default
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue,
              let enumerator = manager.enumerator(atPath: folder.path)
        else { throw LocalSpeechError.unreadableFolder(folder.path) }
        // Paths inside the folder, kept under the folder exactly as it was given.
        for case let relative as String in enumerator {
            let components = relative.split(separator: "/")
            guard let last = components.last, !components.contains(where: { $0.hasPrefix(".") }) else { continue }
            let url = folder.appending(path: relative)
            let entry = Entry(name: last.lowercased(), path: url.path, depth: components.count)
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                directories.append(entry)
            } else {
                files.append(entry)
            }
        }
        // Nearest first; then the smaller int8 weights when both kinds are there; then by name.
        let order: (Entry, Entry) -> Bool = { a, b in
            if a.depth != b.depth { return a.depth < b.depth }
            let aSmall = a.name.contains("int8"), bSmall = b.name.contains("int8")
            if aSmall != bSmall { return aSmall }
            return a.path < b.path
        }
        files.sort(by: order)
        directories.sort(by: order)
    }

    func first(where match: (String) -> Bool) -> String? {
        files.first { match($0.name) }?.path
    }

    func all(where match: (String) -> Bool) -> [String] {
        files.filter { match($0.name) }.map(\.path).sorted()
    }
}
