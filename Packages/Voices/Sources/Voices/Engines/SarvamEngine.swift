// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2025 LiveKit, Inc.
// Source: livekit-plugins/livekit-plugins-sarvam/livekit/plugins/sarvam/tts.py and models.py.
// The voice list, the key check, the book language mapping and the mapping to our errors are ours. The idle
// keepalive of pooled sockets (`_keepalive_loop`) is not ported: a socket the server closed fails its next run,
// which the retry loop repeats on a fresh one.

import Foundation

/// The models' speaker lists (`models.py`).
public enum SarvamModels {
    /// `SarvamTTSModels`.
    public static let models = ["bulbul:v3", "bulbul:v4-flash"]

    /// `SarvamTTSLanguages`.
    public static let languages = [
        "as-IN", "bn-IN", "brx-IN", "doi-IN", "en-IN", "gu-IN", "hi-IN", "kn-IN", "kok-IN", "ks-IN", "mai-IN",
        "ml-IN", "mni-IN", "mr-IN", "ne-IN", "od-IN", "pa-IN", "sa-IN", "sat-IN", "sd-IN", "ta-IN", "te-IN",
        "ur-IN",
    ]

    /// `BULBUL_V4_FLASH_SPEAKERS`.
    public static let v4FlashSpeakers = [
        "kangkana_as_conversational", "mouchumi_as_conversational", "bappa_bn_conversation",
        "roopa_bn_conversational", "bimal_bn_suspense", "aditi_en_stories", "aparna_en_companion",
        "aparna_en_edtech", "ashwin_en_sports", "ashwin_en_sports_energetic", "chandrika_en_stories",
        "dev_en_recovery", "dev_en_conversational", "deven_en_conversation", "ishita_en_customer",
        "ishita_en_medical", "ishita_en_numbers", "ishita_en_social", "ishita_en_stories", "kalpit_en_edtech",
        "nachiket_en_ads", "neha_en_customer", "neha_en_latenight", "nupur_en_kids", "ojas_en_social",
        "ritu_en_edtech", "ritu_en_latenight", "ritu_en_medical", "ritu_en_reels", "rohan_en_recovery",
        "roopa_en_conversational", "rustom_en_suspense", "sanchita_en_companion", "sanchita_en_insurance",
        "sanchita_en_recovery", "sanchita_en_market", "sanchita_en_social", "shabana_en_edtech",
        "shalini_en_companion", "shalini_en_customer", "shubh_en_narration", "shubh_en_numbers", "shubh_en_ads",
        "shubh_en_recovery", "shubh_en_audiobook", "shubh_en_narration_gentle", "shubh_en_sports",
        "simran_en_narration", "simran_en_automobile", "simran_en_conversation", "simran_en_customer",
        "simran_en_edtech", "simran_en_edtech_bot", "simran_en_sales", "simran_en_recovery", "simran_en_ads",
        "simran_en_therapist", "sunny_en_social", "varun_en_ads", "varun_en_suspense", "zarina_en_conversation",
        "amelia_en_conversational", "sophia_en_conversational", "girish_en_documentary", "girish_en_devotional",
        "payal_en_edtech", "sarang_en_narration", "ishita_enhi_companion", "ishita_enhi_customer",
        "ishita_enhi_customer_expressive", "sanchita_enhi_companion", "shalini_enhi_companion",
        "shalini_enhi_customer", "shubh_enhi_companion", "shubh_enhi_ads", "shubh_enhi_banking",
        "simran_enhi_companion", "simran_enhi_customer", "simran_enhi_banking_expressive", "sunny_enhi_customer",
        "bhavik_gu_conversation", "pooja_gu_conversational", "pooja_gu_customer", "aayan_hi_conversational",
        "amit_hi_conversational", "ashutosh_hi_conversational", "kabir_hi_conversational",
        "kavya_hi_conversational", "manan_hi_conversational", "rahul_hi_conversational", "sumit_hi_conversational",
        "aditya_hi_conversational", "aditya_hi_sales", "anand_hi_documentary", "anand_hi_news",
        "aparna_hi_customer", "aparna_hi_kyc", "ashok_hi_character", "ashok_hi_news", "chhavi_hi_kids",
        "ishita_hi_ads", "ishita_hi_edtech", "ishita_hi_banking", "ishita_hi_ads_informal", "ishita_hi_devotional",
        "ishita_hi_numbers", "ishita_hi_social", "kunal_hi_kids", "mahesh_hi_documentary", "mani_hi_devotional",
        "mani_hi_conversational", "mohit_hi_conversational", "nachiket_hi_devotional", "priya_hi_recovery",
        "ratan_hi_latenight", "ratan_hi_customer_expressive", "ratan_hi_documentary", "ratan_hi_devotional",
        "ratan_hi_recovery", "ratan_hi_social", "ratan_hi_sports", "ratan_hi_latenight_warm", "rehan_hi_social",
        "ritu_hi_customer_utility", "ritu_hi_kids", "ritu_hi_conversation", "ritu_hi_customer", "ritu_hi_edtech",
        "ritu_hi_ads_formal", "ritu_hi_banking", "ritu_hi_ads_informal", "ritu_hi_insurance", "ritu_hi_edtech_bot",
        "ritu_hi_medical", "ritu_hi_sales", "ritu_hi_reels", "ritu_hi_social", "ritu_hi_customer_warm",
        "ritu_hi_social_lively", "roopa_hi_companion", "roopa_hi_narration", "roopa_hi_recovery",
        "roopa_hi_market", "roopa_hi_conversational", "sanchita_hi_assistant", "sanchita_hi_edtech",
        "sanchita_hi_banking", "sanchita_hi_feedback", "sanchita_hi_ads_formal", "sanchita_hi_ads_informal",
        "sanchita_hi_interview", "sanchita_hi_romantic", "sanchita_hi_market", "sanchita_hi_social",
        "sanchita_hi_kyc", "sarika_hi_conversation", "shalini_hi_companion", "shalini_hi_social",
        "shreya_hi_conversational", "shreya_hi_news", "shruti_hi_edtech", "shubh_hi_customer", "shubh_hi_ecomm",
        "shubh_hi_stories_mixed", "shubh_hi_devotional", "shubh_hi_ads", "shubh_hi_recovery",
        "shubh_hi_stories_dramatic", "simran_hi_assistant", "simran_hi_narration", "simran_hi_automobile",
        "simran_hi_conversation", "simran_hi_news_breaking", "simran_hi_social_energetic",
        "simran_hi_social_excited", "simran_hi_latenight", "simran_hi_news", "simran_hi_recovery",
        "simran_hi_sales", "suchitra_hi_ecomm", "suhani_hi_social", "sunny_hi_ads", "sunny_hi_reels",
        "tarun_hi_conversational", "tarun_hi_sales", "chaitra_hi_customer", "shilpa_hi_narration",
        "tanya_hi_narration", "aarti_hi_customer", "advait_hi_character", "aryaman_hi_ads", "chirag_hi_social",
        "girish_hi_devotional", "mukul_hi_ads", "mukul_hi_suspense", "suman_hi_companion", "vaibhav_hi_social",
        "vandana_hi_ecomm", "vipul_hi_social", "chaitra_kn_conversation", "chaitra_kn_narration",
        "chetan_kn_conversation", "suchitra_kn_narration", "ishita_mr_conversational", "mrunal_mr_narration",
        "neha_mr_narration", "nilesh_mr_conversation", "ritu_mr_insurance", "ritu_mr_narration",
        "rupali_mr_stories", "soham_mr_narration", "mukul_mr_stories", "anand_pa_conversation",
        "anand_pa_customer", "harpreet_pa_narration", "jaspal_pa_banking", "gokul_ta_narration", "vetri_ta_ads",
        "vetri_ta_suspense", "vijay_ta_narration", "kavitha_te_conversation", "kavitha_te_narration",
        "pooja_te_conversation", "tarun_te_narration",
    ]

    /// `MODEL_SPEAKER_COMPATIBILITY["bulbul:v3"]["female"]`.
    public static let v3Female = [
        "ritu", "pooja", "simran", "kavya", "ishita", "shreya", "priya", "neha", "roopa", "amelia", "sophia",
        "suhani", "rupali", "tanya", "shruti", "kavitha",
    ]

    /// `MODEL_SPEAKER_COMPATIBILITY["bulbul:v3"]["male"]`.
    public static let v3Male = [
        "shubh", "rahul", "amit", "ratan", "rohan", "dev", "manan", "sumit", "aditya", "kabir", "varun", "aayan",
        "ashutosh", "advait",
    ]

    /// `MODEL_SPEAKER_COMPATIBILITY["bulbul:v3"]["all"]`.
    public static let v3All = [
        "shubh", "ritu", "rahul", "pooja", "simran", "kavya", "amit", "ratan", "rohan", "dev", "ishita", "shreya",
        "manan", "sumit", "priya", "aditya", "kabir", "neha", "varun", "roopa", "aayan", "ashutosh", "advait",
        "amelia", "sophia", "suhani", "rupali", "tanya", "shruti", "kavitha",
    ]

    /// `MODEL_SPEAKER_COMPATIBILITY[model]["all"]`, nil for an unknown model.
    public static func compatibleSpeakers(_ model: String) -> [String]? {
        switch model {
        case "bulbul:v3": v3All
        case "bulbul:v4-flash": v4FlashSpeakers
        default: nil
        }
    }
}

/// The options of the Sarvam plugin (`SarvamTTSOptions`), with the checks of `TTS.__init__` and `update_options`.
public struct SarvamOptions: Sendable, Hashable {
    public static let baseURL = "https://api.sarvam.ai/text-to-speech"
    public static let wsURL = "wss://api.sarvam.ai/text-to-speech/ws"
    public static let allowedBitrates: Set<String> = ["32k", "64k", "96k", "128k", "192k"]
    public static let allowedCodecs: Set<String> = ["mp3", "opus", "flac", "aac", "wav", "linear16", "mulaw", "alaw"]
    public static let allowedSampleRates = [8000, 16000, 22050, 24000, 32000, 44100, 48000]
    /// `_V4_STREAM_SAMPLE_RATES`, `_V4_STREAM_OPUS_SAMPLE_RATES`.
    public static let v4StreamSampleRates = [8000, 16000, 22050, 24000]
    public static let v4StreamOpusSampleRates = [8000, 16000, 24000]
    /// `_CODEC_TO_MIME`.
    public static let codecToMime: [String: String] = [
        "mp3": "audio/mp3", "wav": "audio/wav", "opus": "audio/opus", "flac": "audio/flac", "aac": "audio/aac",
        "linear16": "audio/pcm", "mulaw": "audio/pcm", "alaw": "audio/pcm",
    ]
    static let telephonyCodecs: Set<String> = ["mulaw", "alaw"]
    /// `_PARAM_BOUNDS`, `_V4_PARAM_BOUNDS`.
    static let paramBounds: [String: (Double, Double)] = ["pace": (0.3, 3.0), "temperature": (0.01, 2.0)]
    static let v4ParamBounds: [String: (Double, Double)] = [
        "pitch": (-0.5, 0.5), "pace": (0.5, 2.0), "loudness": (0.1, 2.5), "temperature": (0.01, 1.0),
    ]

    public var targetLanguageCode: LiveKitLanguageCode
    public var speaker: String?
    public var pitch: Double = 0.0
    public var pace: Double = 1.0
    public var loudness: Double = 1.0
    public var temperature: Double = 0.6
    public var outputAudioBitrate: String = "128k"
    public var minBufferSize: Int = 50
    public var maxChunkLength: Int = 150
    public var speechSampleRate: Int = 22050
    public var enablePreprocessing: Bool = false
    public var dictID: String?
    public var model: String = "bulbul:v3"
    public var baseURL: String = SarvamOptions.baseURL
    public var wsURL: String = SarvamOptions.wsURL
    public var sendCompletionEvent: Bool = true
    public var outputAudioCodec: String = "mp3"

    /// `TTS.__init__`'s checks, in its order. `pitch` out of the model's range is clamped (upstream logs a
    /// warning); a bulbul:v4-flash-only value given for another model is kept but unused (upstream warns).
    public init(targetLanguageCode: String = "en-IN", model: String = "bulbul:v3", speaker: String? = nil,
                speechSampleRate: Int = 22050, pitch: Double? = nil, pace: Double = 1.0, loudness: Double? = nil,
                temperature: Double = 0.6, outputAudioBitrate: String = "128k", minBufferSize: Int = 50,
                maxChunkLength: Int = 150, enablePreprocessing: Bool? = nil, dictID: String? = nil,
                baseURL: String = SarvamOptions.baseURL, wsURL: String = SarvamOptions.wsURL,
                sendCompletionEvent: Bool = true, outputAudioCodec: String = "mp3") throws(ProviderOptionError) {
        if PyString.strip(targetLanguageCode).isEmpty {
            throw ProviderOptionError("Target language code is required and cannot be empty")
        }
        if PyString.strip(model).isEmpty { throw ProviderOptionError("Model is required and cannot be empty") }
        let speaker = speaker ?? (model == "bulbul:v4-flash" ? "shubh_en_narration_gentle" : "shubh")
        let pitch = Self.clampPitch(model, pitch ?? 0.0)
        let loudness = loudness ?? 1.0
        try Self.validateParam(model, "pace", pace)
        try Self.validateParam(model, "loudness", loudness)
        try Self.validateParam(model, "temperature", temperature)
        if !Self.allowedBitrates.contains(outputAudioBitrate) {
            throw ProviderOptionError("output_audio_bitrate must be one of \(Self.allowedBitrates.sorted().joined(separator: ", "))")
        }
        if !(30...200).contains(minBufferSize) { throw ProviderOptionError("min_buffer_size must be between 30 and 200") }
        if !(50...500).contains(maxChunkLength) { throw ProviderOptionError("max_chunk_length must be between 50 and 500") }
        if !Self.allowedSampleRates.contains(speechSampleRate) {
            throw ProviderOptionError("Sample rate must be one of 8000, 16000, 22050, 24000, 32000, 44100, or 48000 Hz")
        }
        if !Self.allowedCodecs.contains(outputAudioCodec) {
            throw ProviderOptionError("output_audio_codec must be one of \(Self.allowedCodecs.sorted().joined(separator: ","))")
        }
        if !Self.speakerIsCompatible(model: model, speaker: speaker) {
            let compatible = SarvamModels.compatibleSpeakers(model) ?? []
            throw ProviderOptionError("Speaker '\(speaker)' is not compatible with model '\(model)'. Please choose a compatible speaker from: \(compatible.joined(separator: ", "))")
        }
        self.targetLanguageCode = LiveKitLanguageCode(targetLanguageCode)
        self.model = model
        self.speaker = speaker
        self.speechSampleRate = speechSampleRate
        self.pitch = pitch
        self.pace = pace
        self.loudness = loudness
        self.temperature = temperature
        self.outputAudioBitrate = outputAudioBitrate
        self.minBufferSize = minBufferSize
        self.maxChunkLength = maxChunkLength
        self.enablePreprocessing = enablePreprocessing ?? false
        self.dictID = dictID
        self.baseURL = baseURL
        self.wsURL = wsURL
        self.sendCompletionEvent = sendCompletionEvent
        self.outputAudioCodec = outputAudioCodec
    }

    /// `validate_model_speaker_compatibility`: an unknown model passes (upstream logs a warning).
    public static func speakerIsCompatible(model: String, speaker: String) -> Bool {
        guard let compatible = SarvamModels.compatibleSpeakers(model) else { return true }
        return compatible.contains(speaker.lowercased())
    }

    /// `_param_bounds(model, param)`.
    static func paramBounds(_ model: String, _ param: String) -> (Double, Double)? {
        (model == "bulbul:v4-flash" ? v4ParamBounds : paramBounds)[param]
    }

    /// `_validate_param`.
    static func validateParam(_ model: String, _ param: String, _ value: Double) throws(ProviderOptionError) {
        guard let (low, high) = paramBounds(model, param) else { return }
        if !(low <= value && value <= high) {
            throw ProviderOptionError("\(param) must be between \(PyString.repr(low)) and \(PyString.repr(high)) for model '\(model)'")
        }
    }

    /// `_clamp_pitch`.
    static func clampPitch(_ model: String, _ pitch: Double) -> Double {
        guard let (low, high) = paramBounds(model, "pitch") else { return pitch }
        if !(low <= pitch && pitch <= high) { return max(low, min(high, pitch)) }
        return pitch
    }

    /// `update_options`: changes go to a copy that replaces the options only once every model-dependent limit
    /// holds. Returns true when the model or `send_completion_event` changed, which upstream answers by retiring
    /// the pooled sockets.
    @discardableResult
    public mutating func update(model: String? = nil, targetLanguageCode: String? = nil, speaker: String? = nil,
                                pitch: Double? = nil, pace: Double? = nil, loudness: Double? = nil, temperature: Double? = nil,
                                outputAudioBitrate: String? = nil, minBufferSize: Int? = nil, maxChunkLength: Int? = nil,
                                enablePreprocessing: Bool? = nil, dictID: String? = nil, sendCompletionEvent: Bool? = nil,
                                outputAudioCodec: String? = nil) throws(ProviderOptionError) -> Bool {
        var opts = self
        if let targetLanguageCode {
            if PyString.strip(targetLanguageCode).isEmpty { throw ProviderOptionError("Target language code cannot be empty") }
            opts.targetLanguageCode = LiveKitLanguageCode(targetLanguageCode)
        }
        if let model {
            if PyString.strip(model).isEmpty { throw ProviderOptionError("Model cannot be empty") }
            opts.model = model
        }
        if let speaker {
            if PyString.strip(speaker).isEmpty { throw ProviderOptionError("Speaker cannot be empty") }
            opts.speaker = speaker
        }
        if let pitch { opts.pitch = pitch }
        if let pace { opts.pace = pace }
        if let loudness { opts.loudness = loudness }
        if let temperature { opts.temperature = temperature }
        if let outputAudioBitrate {
            if !Self.allowedBitrates.contains(outputAudioBitrate) {
                throw ProviderOptionError("output_audio_bitrate must be one of \(Self.allowedBitrates.sorted().joined(separator: ", "))")
            }
            opts.outputAudioBitrate = outputAudioBitrate
        }
        if let minBufferSize {
            if !(30...200).contains(minBufferSize) { throw ProviderOptionError("min_buffer_size must be between 30 and 200") }
            opts.minBufferSize = minBufferSize
        }
        if let maxChunkLength {
            if !(50...500).contains(maxChunkLength) { throw ProviderOptionError("max_chunk_length must be between 50 and 500") }
            opts.maxChunkLength = maxChunkLength
        }
        if let enablePreprocessing { opts.enablePreprocessing = enablePreprocessing }
        if let dictID { opts.dictID = dictID }
        if let sendCompletionEvent { opts.sendCompletionEvent = sendCompletionEvent }
        if let outputAudioCodec {
            if !Self.allowedCodecs.contains(outputAudioCodec) {
                throw ProviderOptionError("output_audio_codec must be one of \(Self.allowedCodecs.sorted().joined(separator: ","))")
            }
            opts.outputAudioCodec = outputAudioCodec
        }
        if let speaker = opts.speaker, !Self.speakerIsCompatible(model: opts.model, speaker: speaker) {
            let compatible = SarvamModels.compatibleSpeakers(opts.model) ?? []
            throw ProviderOptionError("Speaker '\(speaker)' incompatible with \(opts.model). Compatible speakers: \(compatible.joined(separator: ", "))")
        }
        try Self.validateParam(opts.model, "pace", opts.pace)
        try Self.validateParam(opts.model, "loudness", opts.loudness)
        try Self.validateParam(opts.model, "temperature", opts.temperature)
        opts.pitch = Self.clampPitch(opts.model, opts.pitch)
        let reconnect = opts.model != self.model || opts.sendCompletionEvent != self.sendCompletionEvent
        self = opts
        return reconnect
    }

    /// `_model_extra_fields(opts)`.
    public func modelExtraFields() -> [(String, PyJSON)] {
        var extra: [(String, PyJSON)] = [("temperature", .float(temperature))]
        if model == "bulbul:v4-flash" {
            extra.append(("pitch", .float(pitch)))
            extra.append(("loudness", .float(loudness)))
            extra.append(("enable_preprocessing", .bool(enablePreprocessing)))
        }
        if let dictID { extra.append(("dict_id", .string(dictID))) }
        return extra
    }

    /// `_websocket_url(opts)`, with its check of the streaming sample rates of bulbul:v4-flash.
    public func websocketURL() throws(ProviderOptionError) -> String {
        var url = wsURL
        if model == "bulbul:v4-flash" {
            let allowed = outputAudioCodec == "opus" ? Self.v4StreamOpusSampleRates : Self.v4StreamSampleRates
            if !allowed.contains(speechSampleRate) {
                throw ProviderOptionError("speech_sample_rate must be one of \(allowed.map(String.init).joined(separator: ", ")) when streaming bulbul:v4-flash with codec '\(outputAudioCodec)'")
            }
            let trimmed = Self.rstripSlash(url)
            if !trimmed.hasSuffix("/v2") { url = "\(trimmed)/v2" }
        }
        return "\(url)?model=\(model)&send_completion_event=\(sendCompletionEvent ? "True" : "False")"
    }

    static func rstripSlash(_ text: String) -> String {
        var s = Substring(text)
        while s.hasSuffix("/") { s = s.dropLast() }
        return String(s)
    }

    /// The REST payload of `ChunkedStream._run`.
    public func restBody(text: String) -> PyJSON {
        .object([
            ("target_language_code", .string(targetLanguageCode.code)),
            ("text", .string(text)),
            ("speaker", speaker.map(PyJSON.string) ?? .null),
            ("pace", .float(pace)),
            ("speech_sample_rate", .int(speechSampleRate)),
            ("model", .string(model)),
            ("output_audio_bitrate", .string(outputAudioBitrate)),
            ("min_buffer_size", .int(minBufferSize)),
            ("max_chunk_length", .int(maxChunkLength)),
            ("output_audio_codec", .string(outputAudioCodec)),
        ] + modelExtraFields())
    }

    /// The `config` message of `send_task`.
    public func configMessage() -> String {
        PyJSON.object([("type", "config"), ("data", .object([
            ("target_language_code", .string(targetLanguageCode.code)),
            ("speaker", speaker.map(PyJSON.string) ?? .null),
            ("pace", .float(pace)),
            ("model", .string(model)),
            ("speech_sample_rate", .int(speechSampleRate)),
            ("output_audio_codec", .string(outputAudioCodec)),
            ("output_audio_bitrate", .string(outputAudioBitrate)),
            ("min_buffer_size", .int(minBufferSize)),
            ("max_chunk_length", .int(maxChunkLength)),
        ] + modelExtraFields()))]).encoded()
    }

    /// The audio the codec gives once decoded: telephony codecs become PCM.
    public var encoding: AudioEncoding {
        switch outputAudioCodec {
        case "linear16", "mulaw", "alaw": .pcm16(sampleRate: speechSampleRate, channels: 1)
        case "wav": .wav
        case "opus": .opus
        case "flac": .flac
        case "aac": .aac
        default: .mp3
        }
    }
}

/// G.711 decoding (`_build_mulaw_table`, `_build_alaw_table`, `_decode_telephony`).
public enum SarvamTelephony {
    public static let mulawTable: [Int16] = (0..<256).map { i in
        let u = (~i) & 0xFF
        let sign = (u & 0x80) != 0 ? -1 : 1
        let exponent = (u >> 4) & 0x07
        let mantissa = u & 0x0F
        let sample = ((mantissa << 3) + 0x84) << exponent
        return Int16(sign * (sample - 0x84))
    }

    public static let alawTable: [Int16] = (0..<256).map { i in
        let a = i ^ 0x55
        let sign = (a & 0x80) != 0 ? 1 : -1
        let exponent = (a >> 4) & 0x07
        let mantissa = a & 0x0F
        let sample = exponent == 0 ? (mantissa << 4) + 8 : ((mantissa << 4) + 0x108) << (exponent - 1)
        return Int16(sign * sample)
    }

    /// `_decode_telephony(codec, data)`: 8-bit samples to little-endian 16-bit PCM.
    public static func decode(_ codec: String, _ data: Data) throws(ProviderOptionError) -> Data {
        let table: [Int16]
        switch codec {
        case "mulaw": table = mulawTable
        case "alaw": table = alawTable
        default: throw ProviderOptionError("_decode_telephony does not support codec: \(codec)")
        }
        var out = Data(capacity: data.count * 2)
        for byte in data {
            let sample = UInt16(bitPattern: table[Int(byte)])
            out.append(UInt8(sample & 0xFF))
            out.append(UInt8(sample >> 8))
        }
        return out
    }
}

/// Sarvam: Indian languages. Whole clips over REST (`ChunkedStream`, base64 pieces in `audios`) and sessions
/// over the pooled WebSocket (`SynthesizeStream`). No word times.
public struct SarvamEngine: CloudEngine, StreamingEngine {
    public var kind: EngineKind { .sarvam }
    /// Ours: one book sentence per request; Sarvam's own limit is larger.
    public var maxCharacters: Int { 1500 }

    public var options: SarvamOptions

    public var pools: SocketPools

    public init(options: SarvamOptions = try! SarvamOptions(), pools: SocketPools = .shared) {
        self.options = options
        self.pools = pools
    }

    /// `USER_AGENT`, sent only with `ProviderIdentity.upstream`. The Python version it carries cannot be known
    /// here, so it reads "3".
    public static let upstreamUserAgent = "Livekit/\(ProviderIdentity.upstreamPluginVersion) Python/3"
    static var userAgent: String { ProviderIdentity.current == .upstream ? upstreamUserAgent : ProviderIdentity.appName }

    /// Ours: the voice's speaker and model, and the book's language as Sarvam names it ("hi" → "hi-IN").
    func options(for voice: VoiceInfo, language: String) -> SarvamOptions {
        var opts = options
        if !voice.model.isEmpty { opts.model = voice.model }
        if !voice.voiceID.isEmpty { opts.speaker = voice.voiceID }
        opts.pitch = SarvamOptions.clampPitch(opts.model, opts.pitch)
        opts.targetLanguageCode = LiveKitLanguageCode(Self.sarvamLanguage(language))
        return opts
    }

    /// Ours: a supported tag as it is, a supported base language with "-IN", else English (India).
    static func sarvamLanguage(_ tag: String) -> String {
        let normalized = LiveKitLanguageCode(tag).code
        if SarvamModels.languages.contains(normalized) { return normalized }
        let base = LanguageTag.base(tag)
        return SarvamModels.languages.first { LanguageTag.base($0) == base } ?? "en-IN"
    }

    static func key(_ credentials: Credentials) throws -> String {
        let key = credentials.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw EngineError.notConfigured }
        return key
    }

    // MARK: ChunkedStream

    public static func restRequest(text: String, options: SarvamOptions, apiKey: String, timeout: Double) throws -> URLRequest {
        guard let url = URL(string: options.baseURL) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "api-subscription-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = options.restBody(text: text).data(.python)
        return request
    }

    /// `ChunkedStream._run`, errors as upstream raises them.
    public static func chunked(text: String, options: SarvamOptions, apiKey: String, transport: any HTTPTransport,
                               connectOptions: APIConnectOptions = .default) async throws -> [Data] {
        let request = try restRequest(text: text, options: options, apiKey: apiKey, timeout: connectOptions.timeout)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await ProviderHTTP.send(request, transport: transport, raiseForStatus: false)
        } catch {
            switch error {
            case .timeout: throw APIError.timeout("Sarvam TTS API request timed out")
            case .response: throw APIError.connection("Sarvam TTS API connection error")
            case .other(let cause): throw APIError.connection("Sarvam TTS API connection error: \(cause.localizedDescription)", cause: cause)
            }
        }
        if response.statusCode != 200 {
            let text = String(decoding: data, as: UTF8.self)
            var error = APIError.status("Sarvam TTS API Error (\(response.statusCode)): \(text)", statusCode: response.statusCode, body: text)
            error.retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfterSeconds)
            throw error
        }
        // `res.json()` refuses an answer that is not JSON with `ContentTypeError`, a client error
        let contentType = ProviderHTTP.contentType(response)
        guard contentType == "application/json", let answer = try? PyJSON.parse(data) else {
            throw APIError.connection("Sarvam TTS API connection error: Attempt to decode JSON with unexpected mimetype: \(contentType)")
        }
        guard let audios = answer["audios"]?.arrayValue, !audios.isEmpty else {
            throw APIError.connection("Sarvam TTS API response invalid: no audio data")
        }
        return try audios.map { item in
            var bytes = try PyCompat.b64decode(item.string ?? "")
            if SarvamOptions.telephonyCodecs.contains(options.outputAudioCodec) {
                bytes = try SarvamTelephony.decode(options.outputAudioCodec, bytes)
            }
            return bytes
        }
    }

    public func synthesize(_ request: SynthesisRequest, credentials: Credentials, transport: any HTTPTransport) async throws -> SpeechClip {
        let key = try Self.key(credentials)
        let opts = options(for: request.voice, language: request.language)
        let pieces = try await ProviderErrors.mapped {
            try await Self.chunked(text: request.text, options: opts, apiKey: key, transport: transport)
        }
        var segment = SegmentAudio()
        segment.pieces = pieces.filter { !$0.isEmpty }
        return Self.clip(segment, options: opts, text: request.text)
    }

    /// Several WAV pieces cannot be joined as bytes, so their samples are; other codecs are joined as they are.
    static func clip(_ audio: SegmentAudio, options: SarvamOptions, text: String) -> SpeechClip {
        if options.outputAudioCodec == "wav", audio.pieces.count > 1 {
            var joined = SegmentAudio()
            joined.pieces = audio.pieces.map { $0.count > 44 && $0.prefix(4) == Data("RIFF".utf8) ? $0.dropFirst(44) : $0 }
            return ProviderClip.make(joined, encoding: .pcm16(sampleRate: options.speechSampleRate, channels: 1), text: text)
        }
        return ProviderClip.make(audio, encoding: options.encoding, text: text)
    }

    // MARK: SynthesizeStream

    /// `tokenize.basic.SentenceTokenizer()`, the plugin's sentence splitter.
    public static let sentenceTokenizer = BasicSentenceTokenizer()

    public static func socketRequest(options: SarvamOptions, apiKey: String) throws -> URLRequest {
        let address = try options.websocketURL()
        guard let url = URL(string: address) else { throw EngineError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "api-subscription-key")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    /// `_error_status_code(error_data)`: `code` as an int or a three-digit string, else a "400: …" message
    /// prefix, else -1. Python's `\s`, `\d` and `int()` accept any Unicode space and decimal digit.
    public static func errorStatusCode(_ errorData: PyJSON) -> Int {
        guard case .object = errorData else { return -1 }
        if let code = errorData["code"] {
            switch code {
            case .bool: return -1
            case .int(let i): return i
            case .string(let s):
                if let value = threeDigits(Array(s.unicodeScalars), requireColon: false) { return value }
            default: break
            }
        }
        let message: String
        switch errorData["message"] {
        case nil: message = ""
        case .string(let s)?: message = s
        case let other?: message = PyCompat.repr(other)
        }
        return threeDigits(Array(message.unicodeScalars), requireColon: true) ?? -1
    }

    /// `\s*\d{3}\s*` as a full match, or `\s*(\d{3})\s*:` as a match at the start.
    static func threeDigits(_ s: [Unicode.Scalar], requireColon: Bool) -> Int? {
        var i = 0
        while i < s.count, PyString.isSpace(s[i]) { i += 1 }
        var value = 0
        for _ in 0..<3 {
            guard i < s.count, s[i].properties.numericType == .decimal, let digit = s[i].properties.numericValue else { return nil }
            value = value * 10 + Int(digit)
            i += 1
        }
        while i < s.count, PyString.isSpace(s[i]) { i += 1 }
        if requireColon { return i < s.count && s[i] == ":" ? value : nil }
        return i == s.count ? value : nil
    }

    /// What one text message from the socket means (`_handle_websocket_message`).
    public enum SocketEvent: Equatable {
        case keepReading
        case audio(Data)
        case final
    }

    /// `_handle_websocket_message` and its helpers.
    public static func handle(_ text: String, codec: String) throws -> SocketEvent {
        guard let response = try? PyCompat.loads(text) else { return .keepReading }
        guard case .object = response else {
            throw APIError.status("Message processing error: '\(response.pythonTypeName)' object has no attribute 'get'. Raw server message: \(text)",
                                  body: PyCompat.repr(.object([("raw_message", .string(text))])))
        }
        guard let type = response["type"], type.pyTruthy else { return .keepReading }
        switch type.string {
        case "audio":
            guard let audio = response.pyGet("data", "audio"), audio.pyTruthy, let value = audio.string else { return .keepReading }
            // an undecodable piece is skipped (upstream logs it)
            guard var bytes = try? PyCompat.b64decode(value) else { return .keepReading }
            if SarvamOptions.telephonyCodecs.contains(codec) {
                guard let decoded = try? SarvamTelephony.decode(codec, bytes) else { return .keepReading }
                bytes = decoded
            }
            return .audio(bytes)
        case "error":
            let data = response["data"] ?? .object([])
            let code = errorStatusCode(data)
            throw APIError.status("TTS API error from Sarvam (status \(code))", statusCode: code,
                                  requestID: data["request_id"]?.string)
        case "event":
            return response.pyGet("data", "event_type")?.string == "final" ? .final : .keepReading
        default:
            return .keepReading
        }
    }

    /// `_run_ws` for one segment: config, the sentences, flush, then audio until the `final` event or a graceful
    /// close.
    public static func run(text: String, options: SarvamOptions, socket: any WebSocketConnection,
                           connectOptions: APIConnectOptions, progress: RetryLoop.StreamAttempt) async throws -> SegmentAudio {
        var audio = SegmentAudio()
        let rate: Double? = SarvamOptions.telephonyCodecs.contains(options.outputAudioCodec) || options.outputAudioCodec == "linear16"
            ? Double(options.speechSampleRate * 2) : nil
        do {
            do {
                try await socket.send(text: options.configMessage())
                for token in ProviderSessions.tokens(sentenceTokenizer, text) {
                    try await socket.send(text: PyJSON.object([("type", "text"), ("data", .object([("text", .string(token))]))]).encoded())
                }
                try await socket.send(text: PyJSON.object([("type", "flush")]).encoded())
            } catch is CancellationError {
                throw CancellationError()
            } catch is WebSocketClosed {
                throw APIError.connection("Sarvam TTS WebSocket transport closed before send completed")
            } catch {
                throw APIError.connection("Send task failed: \(error.localizedDescription)", cause: error)
            }
            while true {
                let message: WebSocketMessage
                do {
                    message = try await ProviderTimeout.run(.seconds(connectOptions.timeout)) { try await socket.receive() }
                } catch is ProviderTimeout {
                    throw APIError.timeout("WebSocket receive timeout")
                } catch let closed as WebSocketClosed {
                    if [1000, 1001].contains(closed.code) { return audio }
                    let raw = PyJSON.object([("msg_type", "8"), ("close_code", .int(closed.code)),
                                             ("close_reason", closed.reason.isEmpty ? .null : .string(closed.reason))])
                    let style = PyJSON.Style(itemSeparator: ", ", keySeparator: ": ", ensureASCII: false)
                    throw APIError.status("Sarvam TTS WebSocket closed with non-graceful status: \(raw.encoded(style))",
                                          statusCode: closed.code, body: PyCompat.repr(raw))
                }
                guard let textMessage = ProviderSessions.text(message) else { continue }
                switch try handle(textMessage, codec: options.outputAudioCodec) {
                case .keepReading: continue
                case .audio(let bytes): audio.push(bytes, progress: progress, bytesPerSecond: rate)
                case .final: return audio
                }
            }
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.status("TTS WebSocket session failed: \(error.localizedDescription)")
        }
    }

    public func capabilities(for voice: VoiceInfo) -> StreamCapabilities {
        StreamCapabilities(streaming: true, alignedTranscript: false)
    }

    func pool(_ opts: SarvamOptions, key: String, credentials: Credentials, ws: any WebSocketTransport,
              options connect: APIConnectOptions) throws -> WebSocketPool {
        // the model and the completion setting are in the address, so the address keys the pool
        let address = try opts.websocketURL()
        return pools.pool(kind: kind, credentials: credentials, settings: address, transport: ws, options: connect,
                                       maxSessionDuration: 3600, markRefreshedOnGet: false) {
            do {
                return try Self.socketRequest(options: opts, apiKey: key)
            } catch {
                throw APIError.connection("WebSocket connection failed: \(error.localizedDescription)", cause: error)
            }
        }
    }

    public func open(voice: VoiceInfo, language: String, credentials: Credentials, http: any HTTPTransport,
                     ws: any WebSocketTransport, options connect: APIConnectOptions) async throws -> any SpeechSession {
        let key = try Self.key(credentials)
        let base = self
        return ProviderSessions.segments(options: connect) { request, progress in
            let opts = base.options(for: request.voice, language: request.language)
            let pool = try base.pool(opts, key: key, credentials: credentials, ws: ws, options: connect)
            let audio = try await ProviderSessions.pooled(pool) { socket in
                try await Self.run(text: request.text, options: opts, socket: socket, connectOptions: connect, progress: progress)
            }
            return Self.clip(audio, options: opts, text: request.text)
        }
    }

    /// Ours: closes the sockets kept for this service.
    public func forget() async { await pools.close(kind: kind) }

    public func prewarm(credentials: Credentials, ws: any WebSocketTransport) async {
        guard let key = try? Self.key(credentials), let pool = try? pool(options, key: key, credentials: credentials, ws: ws,
                                                                          options: .default) else { return }
        await pool.prewarm()
    }

    // MARK: Ours: key check, voices

    /// Sarvam has no free endpoint to try a key, so a two-letter text is spoken.
    public func check(_ credentials: Credentials, transport: any HTTPTransport) async throws -> ServiceStatus {
        let key = try Self.key(credentials)
        _ = try await ProviderErrors.mapped {
            try await Self.chunked(text: "Hi", options: options, apiKey: key, transport: transport)
        }
        return ServiceStatus(ok: true, message: "Key works")
    }

    /// The speakers of both models, from the plugin's lists. bulbul:v3 speakers speak every Sarvam language;
    /// a bulbul:v4-flash speaker's language is in its name ("ritu_hi_medical").
    public func voices(_ credentials: Credentials, transport: any HTTPTransport) async throws -> [VoiceInfo] {
        _ = try Self.key(credentials)
        var result: [VoiceInfo] = []
        for speaker in SarvamModels.v3All {
            let gender = SarvamModels.v3Female.contains(speaker) ? "Female" : SarvamModels.v3Male.contains(speaker) ? "Male" : ""
            result.append(VoiceInfo(engine: .sarvam, voiceID: speaker, name: speaker.capitalized,
                                    languages: SarvamModels.languages, detail: [gender, "Bulbul v3"].filter { !$0.isEmpty }.joined(separator: " · "),
                                    model: "bulbul:v3"))
        }
        for speaker in SarvamModels.v4FlashSpeakers {
            let parts = speaker.split(separator: "_").map(String.init)
            let code = parts.count > 1 ? parts[1] : ""
            let languages: [String]
            switch code {
            case "enhi": languages = ["en-IN", "hi-IN"]
            case "": languages = []
            default: languages = SarvamModels.languages.filter { LanguageTag.base($0) == code }
            }
            let style = parts.dropFirst(2).joined(separator: " ")
            result.append(VoiceInfo(engine: .sarvam, voiceID: speaker, name: (parts.first ?? speaker).capitalized,
                                    languages: languages, detail: [style, "Bulbul v4 Flash"].filter { !$0.isEmpty }.joined(separator: " · "),
                                    model: "bulbul:v4-flash"))
        }
        return result
    }
}

extension PyJSON {
    /// `type(value).__name__`.
    var pythonTypeName: String {
        switch self {
        case .null: "NoneType"
        case .bool: "bool"
        case .int: "int"
        case .float: "float"
        case .string: "str"
        case .array: "list"
        case .object: "dict"
        }
    }
}

extension ProviderHTTP {
    /// `resp.content_type`: the media type, lowercased; `application/octet-stream` when absent.
    static func contentType(_ response: HTTPURLResponse) -> String {
        guard let header = response.value(forHTTPHeaderField: "Content-Type"), !header.isEmpty else { return "application/octet-stream" }
        return PyString.strip(String(header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0])).lowercased()
    }
}
