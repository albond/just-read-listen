import Dispatch
import Foundation
import SherpaOnnx
import SherpaOnnxC
import Synchronization
import Voices

/// Speaks with models downloaded to the device. Keeps one model in memory: it is started on first use, kept while
/// the same model is asked for, and let go when another one is wanted. All the work runs on its own queue, away
/// from the main thread and from the shared task threads.
public actor LocalSynthesizer: LocalSynthesizing {
    private let queue = DispatchSerialQueue(label: "LocalSpeech.synthesis", qos: .userInitiated)

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// The runtime's engine for the loaded model. It is not safe to share, so it never leaves this actor.
    private var engine: SherpaOnnxOfflineTtsWrapper?
    private var loaded: (id: String, family: ModelFamily)?

    /// Steps of the Supertonic sound refinement: fewer is faster, more is smoother.
    static let supertonicSteps = 6

    /// Worker threads for one sentence: fewer on a phone to keep it cool, more on a Mac.
    static var threads: Int {
        #if os(iOS)
        2
        #else
        4
        #endif
    }

    public init() {}

    public func synthesize(text: String, language: String, speaker: Int, model: InstalledModel) async throws -> SpeechClip {
        let (samples, sampleRate) = try await generate(text: text, language: language, speaker: speaker, model: model)
        let duration = sampleRate > 0 ? Double(samples.count) / Double(sampleRate) : 0
        return SpeechClip(audio: Audio.wav(samples: samples, sampleRate: sampleRate), format: "wav",
                          timings: Timings.estimated(text: text, duration: duration))
    }

    public func unload() async {
        engine = nil
        loaded = nil
    }

    /// Says a short fixed sentence in the language and returns seconds of speech made per second of work.
    /// Starting the model is not counted. Above 1 the model keeps up with reading.
    public func benchmark(model: InstalledModel, language: String) async throws -> Double {
        _ = try load(model)
        let sentence = Self.sampleSentence(for: language)
        let clock = ContinuousClock()
        let start = clock.now
        let (samples, sampleRate) = try await generate(text: sentence, language: language, speaker: 0, model: model)
        let work = clock.now - start
        let workSeconds = Double(work.components.seconds) + Double(work.components.attoseconds) / 1e18
        guard sampleRate > 0, workSeconds > 0 else { return 0 }
        return Double(samples.count) / Double(sampleRate) / workSeconds
    }

    /// A short everyday sentence for timing a model, in the language or else in English.
    public static func sampleSentence(for language: String) -> String {
        switch LanguageTag.base(language) {
        case "uk": "Вечір був тихий, і ми довго читали біля вікна, поки за містом не згасло небо."
        case "ru": "Вечер был тихий, и мы долго читали у окна, пока за городом не погасло небо."
        case "de": "Der Abend war still, und wir lasen lange am Fenster, bis der Himmel über der Stadt dunkel wurde."
        case "fr": "La soirée était calme, et nous avons lu longtemps près de la fenêtre, jusqu'à ce que le ciel s'assombrisse."
        case "es": "La tarde era tranquila, y leímos mucho tiempo junto a la ventana hasta que el cielo se oscureció."
        case "it": "La sera era tranquilla, e abbiamo letto a lungo vicino alla finestra finché il cielo non si è spento."
        case "pt": "A noite estava calma, e lemos muito tempo junto à janela até o céu escurecer sobre a cidade."
        case "pl": "Wieczór był cichy, więc długo czytaliśmy przy oknie, aż niebo nad miastem zgasło."
        case "ja": "静かな夜だったので、私たちは空が暗くなるまで窓辺で本を読んでいました。"
        case "zh": "那是一个安静的夜晚，我们在窗边读了很久的书，直到天色完全暗了下来。"
        case "ko": "조용한 저녁이었고, 우리는 하늘이 어두워질 때까지 창가에서 오랫동안 책을 읽었습니다."
        case "cs": "Večer byl tichý a my jsme dlouho četli u okna, dokud se nad městem nesetmělo."
        case "sk": "Večer bol tichý a dlho sme čítali pri okne, kým sa nad mestom nezotmelo."
        case "bg": "Вечерта беше тиха и дълго четохме до прозореца, докато небето над града не потъмня."
        case "hr": "Večer je bila tiha, i dugo smo čitali kraj prozora dok se nebo nije smračilo."
        case "sl": "Večer je bil tih, in dolgo smo brali ob oknu, dokler se nebo ni stemnilo."
        case "ro": "Seara era liniștită, și am citit mult timp lângă fereastră până când cerul s-a întunecat."
        case "sv": "Kvällen var stilla, och vi läste länge vid fönstret tills himlen mörknade."
        case "da": "Aftenen var stille, og vi læste længe ved vinduet, indtil himlen blev mørk."
        case "et": "Õhtu oli vaikne ja me lugesime kaua akna all, kuni taevas läks pimedaks."
        case "lv": "Vakars bija kluss, un mēs ilgi lasījām pie loga, līdz debesis satumsa."
        case "lt": "Vakaras buvo tylus, ir mes ilgai skaitėme prie lango, kol dangus aptemo."
        case "ga": "Bhí an tráthnóna ciúin, agus léamar ar feadh i bhfad ag an bhfuinneog go dtí gur dhorchaigh an spéir."
        case "mt": "Il-lejla kienet kwieta, u qrajna għal żmien twil ħdejn it-tieqa sakemm is-sema dlam."
        case "bn": "সন্ধ্যাটা শান্ত ছিল, আর আকাশ অন্ধকার না হওয়া পর্যন্ত আমরা অনেকক্ষণ জানালার পাশে বসে পড়েছিলাম।"
        default: "The evening was quiet, and we read by the window for a long time until the sky grew dark."
        }
    }

    /// The languages Supertonic is told by name; any other book language is left for the model to work out
    /// from the text ("na"), because a name it does not know makes it say nothing at all.
    static let supertonicLanguages: Set<String> = [
        "en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu", "id", "it",
        "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi",
    ]

    static func supertonicLanguage(_ language: String) -> String {
        let base = LanguageTag.base(language)
        return supertonicLanguages.contains(base) ? base : "na"
    }

    /// True when the text has a letter or a digit to say.
    static func hasWords(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil }
    }

    // MARK: - Running the model

    final class CancellationFlag: Sendable {
        private let cancelled = Mutex(false)

        init() {}

        func cancel() { cancelled.withLock { $0 = true } }
        var isCancelled: Bool { cancelled.withLock { $0 } }
    }

    static let progressCallback: TtsProgressCallbackWithArg = { _, _, _, arg in
        guard let arg else { return 1 }
        let flag = Unmanaged<CancellationFlag>.fromOpaque(arg).takeUnretainedValue()
        return flag.isCancelled ? 0 : 1
    }

    private func generate(text: String, language: String, speaker: Int, model: InstalledModel) async throws -> ([Float], Int) {
        let engine = try load(model)
        let sampleRate = Int(engine.sampleRate)
        // Text with nothing to say, such as a row of stars between scenes, gives a silent clip, not an error.
        guard Self.hasWords(text) else { return ([], sampleRate) }
        try Task.checkCancellation()

        var settings = SherpaOnnxGenerationConfigSwift()
        settings.speed = 1
        settings.silenceScale = 0.2
        let speakers = Int(engine.numSpeakers)
        settings.sid = speakers > 0 ? min(max(0, speaker), speakers - 1) : 0
        if loaded?.family == .supertonic {
            settings.numSteps = Self.supertonicSteps
            settings.extra = ["lang": Self.supertonicLanguage(language)]
        }
        // Called between sentences; stops the work when the request was cancelled, even from C++ worker threads
        // where Swift's thread-local task pointer is not present.
        let flag = CancellationFlag()
        if Task.isCancelled { flag.cancel() }
        let audio = await withTaskCancellationHandler {
            withExtendedLifetime(flag) {
                let arg = Unmanaged.passUnretained(flag).toOpaque()
                return autoreleasepool {
                    engine.generateWithConfig(text: text, config: settings, callback: Self.progressCallback, arg: arg)
                }
            }
        } onCancel: {
            flag.cancel()
        }
        try Task.checkCancellation()
        let samples = audio.samples
        guard !samples.isEmpty else { throw LocalSpeechError.noAudio }
        let rate = Int(audio.sampleRate)
        return (samples, rate > 0 ? rate : sampleRate)
    }

    /// The engine for the model, started now when it is not the one in memory.
    private func load(_ model: InstalledModel) throws -> SherpaOnnxOfflineTtsWrapper {
        if let engine, loaded?.id == model.id { return engine }
        engine = nil
        loaded = nil

        let family = model.manifest.family
        let files = try LocalModelFiles.find(family: family, in: model.folder)
        try files.checkNotEmpty()

        // The runtime reads the paths while it starts; `withRuntimeConfig` keeps the C strings alive until `body` returns.
        let wrapper = Self.withRuntimeConfig(files) { config in
            SherpaOnnxOfflineTtsWrapper(config: &config)
        }
        guard wrapper.tts != nil, wrapper.sampleRate > 0 else { throw LocalSpeechError.loadFailed(model.manifest.name) }
        engine = wrapper
        loaded = (model.id, family)
        return wrapper
    }

    /// Builds the runtime's settings inside a scoped autorelease pool so temporary UTF-8 C string buffers
    /// remain valid for the entire duration of `body`.
    static func withRuntimeConfig<R>(_ files: LocalModelFiles,
                                     _ body: (inout SherpaOnnxOfflineTtsConfig) throws -> R) rethrows -> R {
        try autoreleasepool {
            try withExtendedLifetime(files) {
                var modelConfig: SherpaOnnxOfflineTtsModelConfig
                switch files.family {
                case .supertonic:
                    modelConfig = sherpaOnnxOfflineTtsModelConfig(
                        numThreads: threads, provider: "cpu",
                        supertonic: sherpaOnnxOfflineTtsSupertonicModelConfig(
                            durationPredictor: files[.durationPredictor], textEncoder: files[.textEncoder],
                            vectorEstimator: files[.vectorEstimator], vocoder: files[.vocoder], ttsJson: files[.ttsJson],
                            unicodeIndexer: files[.unicodeIndexer], voiceStyle: files[.voiceStyle]))
                case .vits:
                    modelConfig = sherpaOnnxOfflineTtsModelConfig(
                        vits: sherpaOnnxOfflineTtsVitsModelConfig(
                            model: files[.model], lexicon: files[.lexicon], tokens: files[.tokens], dictDir: files[.dictDir]),
                        numThreads: threads, provider: "cpu")
                case .matcha:
                    modelConfig = sherpaOnnxOfflineTtsModelConfig(
                        matcha: sherpaOnnxOfflineTtsMatchaModelConfig(
                            acousticModel: files[.acousticModel], vocoder: files[.vocoder], lexicon: files[.lexicon],
                            tokens: files[.tokens], dictDir: files[.dictDir]),
                        numThreads: threads, provider: "cpu")
                case .kokoro:
                    modelConfig = sherpaOnnxOfflineTtsModelConfig(
                        kokoro: sherpaOnnxOfflineTtsKokoroModelConfig(
                            model: files[.model], voices: files[.voices], tokens: files[.tokens], dictDir: files[.dictDir],
                            lexicon: files[.lexicon]),
                        numThreads: threads, provider: "cpu")
                case .kitten:
                    modelConfig = sherpaOnnxOfflineTtsModelConfig(
                        numThreads: threads, provider: "cpu",
                        kitten: sherpaOnnxOfflineTtsKittenModelConfig(
                            model: files[.model], voices: files[.voices], tokens: files[.tokens], lexicon: files[.lexicon]))
                }
                modelConfig.debug = 0
                var config = sherpaOnnxOfflineTtsConfig(model: modelConfig, ruleFsts: files[.ruleFsts], ruleFars: files[.ruleFars],
                                                        maxNumSentences: 1, silenceScale: 0.2)
                return try body(&config)
            }
        }
    }
}
