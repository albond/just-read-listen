import Foundation
import Voices

extension EngineKind {
    /// The service's name as the user knows it.
    static func title(_ kind: EngineKind) -> String {
        switch kind {
        case .elevenLabs: "ElevenLabs"
        case .google: "Google Cloud Text-to-Speech"
        case .gemini: "Gemini"
        case .polly: "Amazon Polly"
        case .azure: "Azure AI Speech"
        case .deepgram: "Deepgram"
        case .cartesia: "Cartesia"
        case .inworld: "Inworld"
        case .server: String(localized: "My server")
        case .local: String(localized: "On this device")
        case .openAI: "OpenAI"
        case .groq: "Groq"
        case .xAI: "xAI"
        case .rime: "Rime"
        case .hume: "Hume"
        case .lmnt: "LMNT"
        case .fishAudio: "Fish Audio"
        case .miniMax: "MiniMax"
        case .speechify: "Speechify"
        case .resemble: "Resemble AI"
        case .neuphonic: "Neuphonic"
        case .sarvam: "Sarvam AI"
        case .liveKit: "LiveKit Inference"
        }
    }

    /// One line on what the service is.
    var subtitle: String {
        switch self {
        case .elevenLabs: String(localized: "Natural voices, billed by characters")
        case .google: String(localized: "WaveNet, Neural2 and Chirp voices")
        case .gemini: String(localized: "Expressive voices from a Gemini API key")
        case .polly: String(localized: "Neural and long-form voices")
        case .azure: String(localized: "Neural voices in many languages")
        case .deepgram: String(localized: "Aura voices, fast")
        case .cartesia: String(localized: "Sonic voices, fast")
        case .inworld: String(localized: "Expressive voices")
        case .server: String(localized: "Any engine that speaks the Open TTS Contract")
        case .local: String(localized: "Small models that run offline")
        case .openAI: String(localized: "GPT voices, or any server that speaks the same API")
        case .groq: String(localized: "Fast voices in English and Arabic")
        case .xAI: String(localized: "Grok voices, streamed")
        case .rime: String(localized: "Voices with word times, streamed")
        case .hume: String(localized: "Octave voices that read with feeling")
        case .lmnt: String(localized: "Lifelike voices, fast")
        case .fishAudio: String(localized: "A large library of voices")
        case .miniMax: String(localized: "Voices in many languages")
        case .speechify: String(localized: "Voices with word times")
        case .resemble: String(localized: "Your own voices, made on Resemble")
        case .neuphonic: String(localized: "Quick voices, streamed")
        case .sarvam: String(localized: "Voices for Indian languages")
        case .liveKit: String(localized: "Voices of several services through one LiveKit Cloud key")
        }
    }

    /// The service's sign in the lists: a plain symbol, not its logo.
    var symbol: String {
        switch self {
        case .elevenLabs: "waveform"
        case .google: "globe"
        case .gemini: "sparkles"
        case .polly: "bird"
        case .azure: "cloud"
        case .deepgram: "waveform.path.ecg"
        case .cartesia: "bolt"
        case .inworld: "theatermasks"
        case .server: "server.rack"
        case .local: "iphone"
        case .openAI: "circle.hexagongrid"
        case .groq: "hare"
        case .xAI: "x.circle"
        case .rime: "snowflake"
        case .hume: "face.smiling"
        case .lmnt: "atom"
        case .fishAudio: "fish"
        case .miniMax: "square.stack.3d.up"
        case .speechify: "text.bubble"
        case .resemble: "person.wave.2"
        case .neuphonic: "brain"
        case .sarvam: "character.bubble"
        case .liveKit: "antenna.radiowaves.left.and.right"
        }
    }

    /// The fields a service asks for, besides its key.
    var needsKeyID: Bool { self == .polly || self == .liveKit }
    var needsRegion: Bool { self == .polly || self == .azure }
    var needsAddress: Bool { self == .server }
    /// A server may need no token at all.
    var keyOptional: Bool { self == .server }

    /// The usual address of a service that can be pointed elsewhere: a compatible server, another region, a
    /// gateway. Nil when the address cannot be changed.
    var defaultAddress: String? {
        switch self {
        case .openAI: OpenAIEngine.defaultBaseURL
        case .groq: GroqEngine.defaultBaseURL
        case .hume: HumeEngine.defaultBaseURL
        case .miniMax: MiniMaxOptions.defaultBaseURL
        case .liveKit: LiveKitInference.defaultURL
        default: nil
        }
    }

    var keyPrompt: String {
        switch self {
        case .polly: String(localized: "Secret access key")
        case .azure: String(localized: "Subscription key")
        case .server: String(localized: "Token, if the server needs one")
        case .liveKit: String(localized: "API secret")
        default: String(localized: "API key")
        }
    }

    var keyIDPrompt: String {
        switch self {
        case .liveKit: String(localized: "API key")
        default: String(localized: "Access key ID")
        }
    }

    var regionPrompt: String {
        switch self {
        case .polly: String(localized: "Region, such as us-east-1")
        case .azure: String(localized: "Region, such as westeurope")
        default: String(localized: "Region")
        }
    }

    /// Where the user gets a key.
    var signUp: URL? {
        switch self {
        case .elevenLabs: URL(string: "https://elevenlabs.io/app/settings/api-keys")
        case .google: URL(string: "https://console.cloud.google.com/apis/library/texttospeech.googleapis.com")
        case .gemini: URL(string: "https://aistudio.google.com/apikey")
        case .polly: URL(string: "https://console.aws.amazon.com/iam/home#/security_credentials")
        case .azure: URL(string: "https://portal.azure.com/#create/Microsoft.CognitiveServicesSpeechServices")
        case .deepgram: URL(string: "https://console.deepgram.com")
        case .cartesia: URL(string: "https://play.cartesia.ai/keys")
        case .inworld: URL(string: "https://platform.inworld.ai")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .groq: URL(string: "https://console.groq.com/keys")
        case .xAI: URL(string: "https://console.x.ai")
        case .rime: URL(string: "https://rime.ai")
        case .hume: URL(string: "https://platform.hume.ai")
        case .lmnt: URL(string: "https://lmnt.com")
        case .fishAudio: URL(string: "https://fish.audio")
        case .miniMax: URL(string: "https://www.minimax.io")
        case .speechify: URL(string: "https://speechify.com/api")
        case .resemble: URL(string: "https://www.resemble.ai")
        case .neuphonic: URL(string: "https://www.neuphonic.com")
        case .sarvam: URL(string: "https://www.sarvam.ai")
        case .liveKit: URL(string: "https://cloud.livekit.io")
        case .server, .local: nil
        }
    }
}
