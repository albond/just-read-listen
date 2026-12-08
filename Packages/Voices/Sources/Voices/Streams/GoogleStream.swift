// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-google/livekit/plugins/google/tts.py.
// The plugin speaks gRPC through the google-cloud SDK (`synthesize_speech`, `streaming_synthesize`), which cannot
// be reached without gRPC. Ported: the option logic (the default model per voice, the voice selection, the gender,
// the SSML wrapper, the encodings) and the request as the REST form of the same protobuf fields.

import Foundation

/// The Google Cloud TTS plugin's options and request.
public enum GoogleLiveKit {
    public static let numChannels = 1
    public static let defaultLanguage = "en-US"

    /// `SsmlVoiceGender`.
    public enum Gender: String, Sendable, Hashable {
        case unspecified = "SSML_VOICE_GENDER_UNSPECIFIED"
        case male = "MALE"
        case female = "FEMALE"
        case neutral = "NEUTRAL"
    }

    /// `_gender_from_str`: anything but "male" and "female" is neutral.
    public static func gender(from text: String) -> Gender {
        switch text {
        case "male": .male
        case "female": .female
        default: .neutral
        }
    }

    /// `texttospeech.AudioEncoding` names.
    public enum AudioEncodingName: String, Sendable, Hashable {
        case pcm = "PCM"
        case linear16 = "LINEAR16"
        case mp3 = "MP3"
        case oggOpus = "OGG_OPUS"
        case mulaw = "MULAW"
        case alaw = "ALAW"
    }

    /// `_encoding_to_mimetype`.
    public static func mimeType(_ encoding: AudioEncodingName) throws -> String {
        switch encoding {
        case .pcm: return "audio/pcm"
        case .linear16: return "audio/wav"
        case .mp3: return "audio/mp3"
        case .oggOpus: return "audio/opus"
        default:
            throw APIError("encoding \(encoding.rawValue) isn't supported, supported encodings: PCM, LINEAR16, MP3, OGG_OPUS",
                           retryable: false)
        }
    }

    /// `VoiceSelectionParams`.
    public struct VoiceSelection: Sendable, Hashable {
        public var languageCode: String
        public var ssmlGender: Gender
        public var modelName: String?
        public var name: String?
        public var voiceCloningKey: String?
    }

    /// Python's `ValueError`.
    public struct InvalidOption: Error, Sendable, Hashable, CustomStringConvertible {
        public let description: String
    }

    /// `_TTSOptions`, filled as `TTS.__init__` fills it.
    public struct Options: Sendable, Hashable {
        public var voice: VoiceSelection
        public var encoding: AudioEncodingName
        public var sampleRate: Int
        public var pitch: Double
        public var effectsProfileID: String
        public var speakingRate: Double
        public var volumeGainDb: Double
        public var enableSSML: Bool
        public var useMarkup: Bool
        public var modelName: String?
        public var prompt: String?
        public var useStreaming: Bool

        public init(language: String? = nil, gender: String? = nil, voiceName: String? = nil, voiceCloningKey: String? = nil,
                    modelName: String? = nil, prompt: String? = nil, sampleRate: Int = 24000, pitch: Double = 0,
                    effectsProfileID: String = "", speakingRate: Double = 1.0, volumeGainDb: Double = 0.0,
                    audioEncoding: AudioEncodingName = .pcm, useStreaming: Bool = true, enableSSML: Bool = false,
                    useMarkup: Bool = false) throws(InvalidOption) {
            if enableSSML {
                if useStreaming { throw InvalidOption(description: "SSML support is not available for streaming synthesis") }
                if useMarkup { throw InvalidOption(description: "SSML support is not available for markup input") }
            }
            let lang = language.map { LiveKitLanguageCode($0).code } ?? defaultLanguage
            // every Google voice has a fixed gender, and some reject NEUTRAL, so a gender is sent only when asked
            let ssmlGender = gender.map(GoogleLiveKit.gender(from:)) ?? .unspecified
            var model = modelName
            if model == nil {
                // chirp 3 voice names are <locale>-<model>-<voice>; only chirp 3 clones voices
                if prompt == nil && (voiceCloningKey != nil || (voiceName.map { $0.lowercased().contains("chirp") } ?? false)) {
                    model = "chirp_3"
                } else {
                    model = "gemini-2.5-flash-tts"
                }
            }
            var voice = VoiceSelection(languageCode: lang, ssmlGender: ssmlGender)
            // model_name must not be set for Chirp 3
            if model != "chirp_3" { voice.modelName = model }
            if let voiceCloningKey {
                voice.voiceCloningKey = voiceCloningKey
            } else if let voiceName {
                voice.name = voiceName
            } else if model == "chirp_3" {
                voice.name = "en-US-Chirp3-HD-Charon"
            } else {
                voice.name = "Charon"
            }
            self.voice = voice
            self.encoding = audioEncoding
            self.sampleRate = sampleRate
            self.pitch = pitch
            self.effectsProfileID = effectsProfileID
            self.speakingRate = speakingRate
            self.volumeGainDb = volumeGainDb
            self.enableSSML = enableSSML
            self.useMarkup = useMarkup
            self.modelName = model
            self.prompt = prompt
            self.useStreaming = useStreaming
        }

        /// The `model` property.
        public var model: String { modelName ?? "Chirp3" }

        /// `TTSCapabilities(streaming=use_streaming)`.
        public var capabilities: StreamCapabilities { StreamCapabilities(streaming: useStreaming, alignedTranscript: false) }
    }

    /// `ChunkedStream._build_ssml`: the text goes in as it is.
    public static func buildSSML(_ text: String) -> String { "<speak>" + text + "</speak>" }

    /// The `SynthesizeSpeechRequest` `ChunkedStream._run` makes, in the REST form of its fields (proto3 JSON:
    /// unset and empty fields left out).
    public static func synthesizeBody(_ opts: Options, text: String) -> PyJSON {
        var input: [(String, PyJSON)]
        if opts.useMarkup {
            input = [("markup", .string(text))]
        } else if opts.enableSSML {
            input = [("ssml", .string(buildSSML(text)))]
        } else {
            input = [("text", .string(text))]
        }
        if let prompt = opts.prompt { input.append(("prompt", .string(prompt))) }
        var voice: [(String, PyJSON)] = [("languageCode", .string(opts.voice.languageCode))]
        if let name = opts.voice.name { voice.append(("name", .string(name))) }
        if opts.voice.ssmlGender != .unspecified { voice.append(("ssmlGender", .string(opts.voice.ssmlGender.rawValue))) }
        if let model = opts.voice.modelName { voice.append(("modelName", .string(model))) }
        if let key = opts.voice.voiceCloningKey { voice.append(("voiceClone", .object([("voiceCloningKey", .string(key))]))) }
        var audio: [(String, PyJSON)] = [("audioEncoding", .string(opts.encoding.rawValue)), ("sampleRateHertz", .int(opts.sampleRate))]
        if opts.pitch != 0 { audio.append(("pitch", .float(opts.pitch))) }
        if !opts.effectsProfileID.isEmpty { audio.append(("effectsProfileId", [.string(opts.effectsProfileID)])) }
        audio.append(("speakingRate", .float(opts.speakingRate)))
        if opts.volumeGainDb != 0 { audio.append(("volumeGainDb", .float(opts.volumeGainDb))) }
        return .object([("input", .object(input)), ("voice", .object(voice)), ("audioConfig", .object(audio))])
    }

    /// The encoding `SynthesizeStream._run` streams with: only OGG_OPUS and PCM stream; others fall back to PCM.
    public static func streamingEncoding(_ encoding: AudioEncodingName) -> AudioEncodingName {
        encoding == .oggOpus || encoding == .pcm ? encoding : .pcm
    }
}
