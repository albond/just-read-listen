import Foundation

// MARK: - Telling what a model is from its files

extension ModelFamily {
    /// The kind of model a set of repository paths holds, judged by the file names; nil when it is none the app
    /// runs. `repo` helps tell Kitten from Kokoro, whose files look alike.
    public static func detect(paths: [String], repo: String = "") -> ModelFamily? {
        let files = ModelRepoFiles(paths: paths)
        if files.isSupertonic { return .supertonic }
        guard files.has("tokens.txt") else { return nil }
        let models = files.modelGroups
        // The runtime on the device reads words through a lexicon; models that need espeak-ng to read are not
        // offered, so the user is told before the download rather than after it.
        if files.has("voices.bin"), !models.isEmpty {
            guard files.hasLexicon else { return nil }
            let named = (paths + [repo]).contains { $0.lowercased().contains("kitten") }
            return named ? .kitten : .kokoro
        }
        let vocoders = models.filter(ModelRepoFiles.isVocoder)
        if !vocoders.isEmpty, models.count - vocoders.count >= 1 { return files.hasLexicon ? .matcha : nil }
        if models.count == 1 {
            // A voice that works on letters needs neither; one that ships espeak data and no lexicon needs espeak.
            if files.hasEspeakData, !files.hasLexicon { return nil }
            return .vits
        }
        return nil
    }
}

/// File names of a repository, read the way the families are told apart.
struct ModelRepoFiles {
    /// Paths outside the espeak-ng data, which the runtime does not use.
    let paths: [String]
    let names: Set<String>
    let hasEspeakData: Bool

    init(paths: [String]) {
        hasEspeakData = paths.contains { Self.isEspeak($0) }
        self.paths = paths.filter { !Self.isEspeak($0) }
        names = Set(self.paths.map { ($0 as NSString).lastPathComponent.lowercased() })
    }

    static func isEspeak(_ path: String) -> Bool {
        path.lowercased().split(separator: "/").contains { $0.hasPrefix("espeak-ng-data") || $0 == "espeak-data" }
    }

    func has(_ name: String) -> Bool { names.contains(name) }

    func hasOnnx(containing part: String) -> Bool {
        names.contains { $0.hasSuffix(".onnx") && $0.contains(part) }
    }

    var hasLexicon: Bool { names.contains { $0.hasPrefix("lexicon") && $0.hasSuffix(".txt") } }

    var isSupertonic: Bool {
        has("tts.json") && hasOnnx(containing: "vector_estimator") && hasOnnx(containing: "vocoder")
            && hasOnnx(containing: "text_encoder") && hasOnnx(containing: "duration_predictor")
            && (has("voice.bin") || has("unicode_indexer.bin"))
    }

    /// ONNX files grouped by model, so "model.onnx" and "model.int8.onnx" count as one model in two variants.
    var modelGroups: [String] {
        Array(Set(paths.filter { $0.lowercased().hasSuffix(".onnx") }.map(Self.variantBase))).sorted()
    }

    static func isVocoder(_ base: String) -> Bool {
        let name = (base as NSString).lastPathComponent.lowercased()
        return name.contains("vocos") || name.contains("hifigan") || name.contains("vocoder")
    }

    /// "vits-ljs.int8.onnx" → "vits-ljs"; "model-fp16.onnx" → "model".
    static func variantBase(_ path: String) -> String {
        var base = String(path.dropLast(".onnx".count))
        for tag in ["int8", "fp16", "fp32", "quant", "quantized", "q8"] {
            for separator in [".", "-", "_"] where base.lowercased().hasSuffix(separator + tag) {
                base = String(base.dropLast(separator.count + tag.count))
            }
        }
        return base
    }

    /// Lower is better: int8 runs fastest on a phone's processor, then full precision, then half precision.
    static func variantRank(_ path: String) -> Int {
        let name = path.lowercased()
        if name.contains("int8") || name.contains("quant") || name.contains("q8") { return 0 }
        if name.contains("fp16") { return 2 }
        return 1
    }
}

// MARK: - The built-in models

/// Small speech models tested with the app, each pinned to one commit. A model found by its address on
/// Hugging Face goes through `makeManifest` instead.
public enum ModelCatalog {
    /// Every built-in model, the recommended one first.
    public static let all: [ModelManifest] = [
        supertonic3, coquiUkrainian, vitsLJSpeech, vitsVCTK, meloEnglish, meloChinese,
        coquiGerman, coquiSpanish, coquiFrench, coquiDutch, coquiHungarian, coquiFinnish, coquiPolish,
        coquiPortuguese, coquiCzech, coquiSlovak, coquiBulgarian, coquiCroatian, coquiSlovenian, coquiRomanian,
        coquiSwedish, coquiDanish, coquiEstonian, coquiLatvian, coquiLithuanian, coquiIrish, coquiMaltese, coquiBengali,
    ]

    /// Every language a built-in voice speaks, as base tags: Apple's system voices and the models above.
    /// The language lists (Settings › Voices, the Listen sheet) are drawn from it.
    public static let languages: [String] = [
        // Apple's system voices.
        "ar", "bg", "bn", "ca", "cs", "da", "de", "el", "en", "es", "fi", "fr", "he", "hi", "hr", "hu", "id", "it",
        "ja", "kk", "kn", "ko", "lt", "ms", "nb", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "ta", "te", "th",
        "tr", "uk", "vi", "yue", "zh",
        // Only the models above.
        "et", "ga", "lv", "mt",
    ]

    public static func manifest(id: String) -> ModelManifest? {
        all.first { $0.id == id }
    }

    /// Built-in models that speak a language, the recommended one first.
    public static func models(speaking language: String) -> [ModelManifest] {
        let wanted = LanguageTag.base(language)
        return all.filter { $0.languages.contains { LanguageTag.base($0) == wanted } }
    }

    /// Models for a list shown without a language: the ones that speak many languages first, then the others by the
    /// name of their first language, so the voices of one language stand together. `name` gives a language's name
    /// in the reader's language; models of one language keep their order in `models`.
    public static func sortedByLanguage(_ models: [ModelManifest], name: (String) -> String) -> [ModelManifest] {
        let keyed = models.enumerated().map { index, model in
            (model: model, index: index, multilingual: model.languages.count > 2,
             name: model.languages.first.map { name(LanguageTag.base($0)) } ?? "")
        }
        return keyed.sorted { a, b in
            if a.multilingual != b.multilingual { return a.multilingual }
            if a.multilingual { return a.index < b.index }
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.index < b.index : order == .orderedAscending
        }
        .map(\.model)
    }

    /// Supertonic 3 by Supertone, in sherpa-onnx's int8 export: 31 languages, ten voices.
    public static let supertonic3 = ModelManifest(
        repo: "csukuangfj2/sherpa-onnx-supertonic-3-tts-int8-2026-05-11",
        revision: "cca5a0e6c96e1d2c720986bf7e75fcc81dee3ae4",
        family: .supertonic,
        name: "Supertonic 3",
        languages: ["en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu",
                    "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi"],
        // The voices are packed in sorted order of Supertone's style names: F1–F5, then M1–M5.
        speakers: (1...5).map { ModelSpeaker(id: $0 - 1, name: "F\($0)") } + (1...5).map { ModelSpeaker(id: $0 + 4, name: "M\($0)") },
        files: [
            ModelFile(path: "LICENSE", size: 1070, gitSHA1: "943171bd72aa0cb70e4e43c4d62ebeb336a2353c"),
            ModelFile(path: "duration_predictor.int8.onnx", size: 3_700_147,
                      sha256: "c3eb91414d5ff8a7a239b7fe9e34e7e2bf8a8140d8375ffb14718b1c639325db",
                      gitSHA1: "3dc0f3ca70185b0ecb20ee812832fa8fd87d5f77"),
            ModelFile(path: "text_encoder.int8.onnx", size: 36_416_150,
                      sha256: "c7befd5ea8c3119769e8a6c1486c4edc6a3bc8365c67621c881bbb774b9902ff",
                      gitSHA1: "001b50875741258a8681a472d63929b2e18abe55"),
            ModelFile(path: "tts.json", size: 8253, gitSHA1: "28575b0793c92607a0f0a292550df9bd17709a79"),
            ModelFile(path: "unicode_indexer.bin", size: 262_144,
                      sha256: "8402ca48e5189a8950138580b0fff64db6f072f24ac07cd54ba8b2fbb9883b30",
                      gitSHA1: "60e3b63f9629563681b4e975ce02ef9ec4e44748"),
            ModelFile(path: "vector_estimator.int8.onnx", size: 78_400_833,
                      sha256: "20cd86fa5c6effedfda0e7cffe5b0569ca401c440a0c3a1d72bf39286c0db3fd",
                      gitSHA1: "f1e72dac1cc5bccc3a71d08c5bc30a31798c96ac"),
            ModelFile(path: "vocoder.int8.onnx", size: 25_991_073,
                      sha256: "e923d60f53f95eb1ce235f1dc33ec56d9c057823c96fa6f8acf98f32b0da6152",
                      gitSHA1: "c293b6b1a51126c69110c7949d1e22e75a77c147"),
            ModelFile(path: "voice.bin", size: 517_168,
                      sha256: "67d5209b0ee8ce6c74105ffbe12fe6a7628aea3b4ba2fcb308a4a67938a93ce8",
                      gitSHA1: "375c035aee0eb7f0fb520a9c5d017ba639f8cac6"),
        ],
        license: "OpenRAIL-M",
        detail: "Supertone · 31 languages · 10 voices · 24 kHz"
    )

    /// Coqui's Ukrainian VITS voice trained on M-AILABS, reading letters directly (lowercase Ukrainian).
    public static let coquiUkrainian = ModelManifest(
        repo: "csukuangfj/vits-coqui-uk-mai",
        revision: "87ea3f7911b8f2b3dbf1f9d6759074fe43073f6e",
        family: .vits,
        name: "Coqui Ukrainian",
        languages: ["uk"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 70_965_753,
                      sha256: "33ef747ff9399c407e72769cd91f18ab6debca7414b25366e414c77e231285cf",
                      gitSHA1: "70d42dfa72dba6b14230f8f0714282e9c2388ea1"),
            ModelFile(path: "tokens.txt", size: 526, gitSHA1: "4259c59b995a10d2d4db29c58dccf66c6cfece86"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · M-AILABS · one voice · 22 kHz"
    )

    /// The original VITS voice trained on LJ Speech, with a CMU pronunciation lexicon.
    public static let vitsLJSpeech = ModelManifest(
        repo: "csukuangfj/vits-ljs",
        revision: "7ac337c834f318e45a34037cb3371cc3929187ff",
        family: .vits,
        name: "VITS LJ Speech",
        languages: ["en-US"],
        speakers: [],
        files: [
            ModelFile(path: "lexicon.txt", size: 3_708_181, gitSHA1: "6bcd828a4152ab29cc50ea3a6f74014c5cf85f21"),
            ModelFile(path: "tokens.txt", size: 1084, gitSHA1: "9cd01fdf95361de438fe87c8ffb6d32ae349f099"),
            ModelFile(path: "vits-ljs.int8.onnx", size: 37_423_560,
                      sha256: "b3aa88de0202a040d7d75bac9dbf1a59d81d60c7369046f32241afa7dec65cc1",
                      gitSHA1: "1e845212d43e0c8b36a6cf9efbb243f9c23d8275"),
        ],
        license: "Apache-2.0",
        detail: "VITS · LJ Speech · one voice · 22 kHz"
    )

    /// The original VITS model trained on VCTK: 109 English speakers, with a CMU pronunciation lexicon.
    public static let vitsVCTK = ModelManifest(
        repo: "csukuangfj/vits-vctk",
        revision: "5d7d647d6ea0f6206544735d74b25d3877c0f9ca",
        family: .vits,
        name: "VITS VCTK",
        languages: ["en-GB"],
        speakers: (0..<109).map { ModelSpeaker(id: $0, name: "Voice \($0 + 1)") },
        files: [
            ModelFile(path: "lexicon.txt", size: 3_708_181, gitSHA1: "6bcd828a4152ab29cc50ea3a6f74014c5cf85f21"),
            ModelFile(path: "tokens.txt", size: 1084, gitSHA1: "9cd01fdf95361de438fe87c8ffb6d32ae349f099"),
            ModelFile(path: "vits-vctk.int8.onnx", size: 39_240_108,
                      sha256: "fce6a16ccab9a99910fe60d6d3c95163ff98cd9043dcfc223371a1f208ffaafd",
                      gitSHA1: "af4d263425a7de64297c0063814f7b1485dbc0f2"),
        ],
        license: "Apache-2.0",
        detail: "VITS · VCTK · 109 voices · 22 kHz"
    )

    /// MyShell's MeloTTS English VITS voices with a pronunciation lexicon: American, British, Indian, Australian and default accents.
    public static let meloEnglish = ModelManifest(
        repo: "csukuangfj/vits-melo-tts-en",
        revision: "9969cf40233d9ee504a6e1cde8aee9bab3ecf985",
        family: .vits,
        name: "MeloTTS English",
        languages: ["en"],
        speakers: [
            ModelSpeaker(id: 0, name: "US"),
            ModelSpeaker(id: 1, name: "UK"),
            ModelSpeaker(id: 2, name: "India"),
            ModelSpeaker(id: 3, name: "Australia"),
            ModelSpeaker(id: 4, name: "Default"),
        ],
        files: [
            ModelFile(path: "LICENSE", size: 1053, gitSHA1: "7c49476032fa4cd6c8faa8eda042f38a31c4ea88"),
            ModelFile(path: "lexicon.txt", size: 4_814_824, gitSHA1: "e62c733f4ee89c5ee9f6fd6d08eda80d3d96c3ad"),
            ModelFile(path: "model.onnx", size: 170_604_201,
                      sha256: "5f72fbbc4105b008de8141049c0535b7a99a527ddb80fcbc0c0ac8a046997544",
                      gitSHA1: "ea04c83106bf0adeb89a8c7d270591c1d8f40ecb"),
            ModelFile(path: "tokens.txt", size: 1440, gitSHA1: "5ec7b51808821ae785a146b086be536b4f84e1e3"),
        ],
        license: "MIT",
        detail: "MyShell · MeloTTS · 5 voices · 44 kHz"
    )

    /// MyShell's MeloTTS Chinese voice, which also reads English words, with a lexicon and Jieba word splitting.
    public static let meloChinese = ModelManifest(
        repo: "csukuangfj/vits-melo-tts-zh_en",
        revision: "a0d5c6a264c0ef92d70d8661d8cc502d79627cd6",
        family: .vits,
        name: "MeloTTS Chinese",
        languages: ["zh", "en"],
        speakers: [],
        files: [
            ModelFile(path: "LICENSE", size: 1053, gitSHA1: "7c49476032fa4cd6c8faa8eda042f38a31c4ea88"),
            ModelFile(path: "date.fst", size: 59_154, gitSHA1: "20ec7f4c077f9ec85ca9d01c4b4f4581f6e552ee"),
            ModelFile(path: "dict/hmm_model.utf8", size: 519_739, gitSHA1: "2e1f807a0f31eeee3abe4cd1e0a0419d143af96a"),
            ModelFile(path: "dict/idf.utf8", size: 5_998_717, gitSHA1: "4ca9cecfc1d4108d639f06b83d42ab930a79fa92"),
            ModelFile(path: "dict/jieba.dict.utf8", size: 5_071_204, gitSHA1: "0015948de30f38fa97dd20adef231c1909bd8efd"),
            ModelFile(path: "dict/pos_dict/char_state_tab.utf8", size: 327_139, gitSHA1: "e1e4d8d815b2938d199f14c922398714286eef95"),
            ModelFile(path: "dict/pos_dict/prob_emit.utf8", size: 1_687_686, gitSHA1: "cc207d11dc958a46f8f91d142bdb330f2b5d28a0"),
            ModelFile(path: "dict/pos_dict/prob_start.utf8", size: 4347, gitSHA1: "433750d56bed6affb5b1b2989044403bcef4448e"),
            ModelFile(path: "dict/pos_dict/prob_trans.utf8", size: 124_159, gitSHA1: "87e5ac5ca772a625f0a0f67352e9b31d6872461c"),
            ModelFile(path: "dict/stop_words.utf8", size: 8974, gitSHA1: "32ac9e67dc44222534de99cc298dccd4b8de9907"),
            ModelFile(path: "dict/user.dict.utf8", size: 49, gitSHA1: "6a42ee4e06fb197d968d2bb39becad65e01b2e57"),
            ModelFile(path: "lexicon.txt", size: 6_837_671, gitSHA1: "1a1119efceca0c2dae243f84061e70e4e3d99710"),
            ModelFile(path: "model.int8.onnx", size: 53_517_430,
                      sha256: "f085f5079e05f039b800aeb542f5253c26a303211b0c6465d0d9387977855a63",
                      gitSHA1: "918a7e5c90be318d1f14e8c3efb4651c3c44bcd7"),
            ModelFile(path: "new_heteronym.fst", size: 21_974, gitSHA1: "478a809252067229211f7f414414f34f98314d9d"),
            ModelFile(path: "number.fst", size: 64_482, gitSHA1: "66c0bd468903fc98d212cd6c3c5b2793ce8eb2c3"),
            ModelFile(path: "phone.fst", size: 88_630, gitSHA1: "2eba908c27ec0767281cad25d322008b16869c5b"),
            ModelFile(path: "tokens.txt", size: 655, gitSHA1: "78ed7abf73cfa7955577a2894388dcd8f5a317c3"),
        ],
        license: "MIT",
        detail: "MyShell · MeloTTS · Chinese and English · one voice · 44 kHz"
    )

    /// Coqui's German VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiGerman = ModelManifest(
        repo: "csukuangfj/vits-coqui-de-css10",
        revision: "b07fb401ae71e8ba50a48f7c22e4a59fa028b854",
        family: .vits,
        name: "Coqui German",
        languages: ["de"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_119,
                      sha256: "e0f2cdd61176558b3da3dcca894809e630485aec3daafcee1768e47f0f5a36c4",
                      gitSHA1: "44eb89914f24266ada452acceb0332329e4e9ac4"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's Spanish VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiSpanish = ModelManifest(
        repo: "csukuangfj/vits-coqui-es-css10",
        revision: "2e424ef1e144e14852cd8e4c42ce237f225e709d",
        family: .vits,
        name: "Coqui Spanish",
        languages: ["es"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_120,
                      sha256: "96ca6d85e11556e0d0bf28b6f9260af6b3b0c6255bbb42abfb836c567358ead0",
                      gitSHA1: "bdce9363bdda5350f300d8962c91ead42cfd60e6"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's French VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiFrench = ModelManifest(
        repo: "csukuangfj/vits-coqui-fr-css10",
        revision: "28c4a51774c8c0dcf8e0dc0571097be7cb161893",
        family: .vits,
        name: "Coqui French",
        languages: ["fr"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_119,
                      sha256: "5638372974d5293c83ccef2fe1a758499a1ba012f7954bd1f3792331ae620227",
                      gitSHA1: "5f035a08fcb6d456d5f0a0bc84d10e7ea5115d59"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's Dutch VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiDutch = ModelManifest(
        repo: "csukuangfj/vits-coqui-nl-css10",
        revision: "847030d2ded69665bd43bd7e49c552e5e726d24a",
        family: .vits,
        name: "Coqui Dutch",
        languages: ["nl"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_118,
                      sha256: "9f059842bdac4c31db63523ebc686ad565daf859dead250d7de7637f186dbf6e",
                      gitSHA1: "5f36c9be0eba2f42ca66af5538f0c6a63f08831e"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's Hungarian VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiHungarian = ModelManifest(
        repo: "csukuangfj/vits-coqui-hu-css10",
        revision: "7e96faefed9883e00c46bd0b9f74a45a60252f8d",
        family: .vits,
        name: "Coqui Hungarian",
        languages: ["hu"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_122,
                      sha256: "7103e5a65b7159b061df732f53fa6fee1c3c5c23ebd04268b2d46fbb55e04acf",
                      gitSHA1: "d639cb371bf428dbac34cce7235596e8f1693915"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's Finnish VITS voice trained on CSS10 by Neon, reading letters directly.
    public static let coquiFinnish = ModelManifest(
        repo: "csukuangfj/vits-coqui-fi-css10",
        revision: "878d1d793353d8fe640a177ea56d3189373110a6",
        family: .vits,
        name: "Coqui Finnish",
        languages: ["fi"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_120,
                      sha256: "2e4f8843ce5fd4836e19b204579ba4dd89b6e4d03c16f6a5cd3c69faed5873a3",
                      gitSHA1: "cd3dffb1d47723a095f52f15d4d381047b4253e1"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · CSS10 · one voice · 22 kHz"
    )

    /// Coqui's Polish VITS voice trained on M-AILABS by Neon, reading letters directly.
    public static let coquiPolish = ModelManifest(
        repo: "csukuangfj/vits-coqui-pl-mai_female",
        revision: "19e9a1a8e697491e5b9849f8f904584792d60fb8",
        family: .vits,
        name: "Coqui Polish",
        languages: ["pl"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_119,
                      sha256: "74bd98e84c42961d58b3523ec2a9a98549480b23c3d9e8e1dd52e2f03eb00575",
                      gitSHA1: "1dc43672b48f2f87fc1e7e1778315496f652640e"),
            ModelFile(path: "tokens.txt", size: 1410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · M-AILABS · one voice · 22 kHz"
    )

    /// A Bangla VITS voice by Mobassir Hossain, trained for Coqui, reading letters directly.
    public static let coquiBengali = ModelManifest(
        repo: "csukuangfj/vits-coqui-bn-custom_female",
        revision: "67008db0c4edb2c4fb20d57ccba91b7e4df50ae1",
        family: .vits,
        name: "Coqui Bengali",
        languages: ["bn"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 114_287_329,
                      sha256: "8d64b23b4069feded76fda6543849516947d06db8dae3d90109e67d12c402323",
                      gitSHA1: "3c5a7651a19cf4820163b456c42a363023bb989d"),
            ModelFile(path: "tokens.txt", size: 585, gitSHA1: "f36adb409b187d44d317e52c77e53495dc5efaa5"),
        ],
        license: "Apache-2.0",
        detail: "Coqui · one voice · 22 kHz"
    )

    /// Coqui's Bulgarian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiBulgarian = ModelManifest(
        repo: "csukuangfj/vits-coqui-bg-cv",
        revision: "3b6d13d6eefa9b8f5d6a8fc7008f9d8551d2317a",
        family: .vits,
        name: "Coqui Bulgarian",
        languages: ["bg"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_122,
                      sha256: "0470968febca79c05fa6bce5edacb813476c7bdd8196b91cdcf935b41cd1c303",
                      gitSHA1: "9c4ff43d76e5130b122dc23cdaaa8c55af9c2372"),
            ModelFile(path: "tokens.txt", size: 1_410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Czech VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiCzech = ModelManifest(
        repo: "csukuangfj/vits-coqui-cs-cv",
        revision: "81d4e59d374abe621e33e96cdd7e79ffd92f7860",
        family: .vits,
        name: "Coqui Czech",
        languages: ["cs"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_037_174,
                      sha256: "980b1b73ea041547963b1276eb17ecf90ec4be7ee2e5f636a9f673b031ec3c3f",
                      gitSHA1: "1bc2dbb900986b12f3c24dde52f1c8101b5ab291"),
            ModelFile(path: "tokens.txt", size: 1_648, gitSHA1: "28336b3776a60c1a2bbd547b83d28c32f735addc"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Danish VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiDanish = ModelManifest(
        repo: "csukuangfj/vits-coqui-da-cv",
        revision: "c8d05eb4394660d40d7955fa2cee9d025950aa6e",
        family: .vits,
        name: "Coqui Danish",
        languages: ["da"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_042_551,
                      sha256: "f8f27b8bcee728b0d103b943afed72329119b408b0d5152234c145e4ad7c1d92",
                      gitSHA1: "38be64f9c027f843e2bd915d8d299a3800a9a964"),
            ModelFile(path: "tokens.txt", size: 1_746, gitSHA1: "d489000c07c6c1b49f858c4744c498767a8ac97b"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Estonian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiEstonian = ModelManifest(
        repo: "csukuangfj/vits-coqui-et-cv",
        revision: "2e5249ce7a605279a5cb9cf70cc6df7ab801a55a",
        family: .vits,
        name: "Coqui Estonian",
        languages: ["et"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_030_265,
                      sha256: "0815c06e59db947862fc12cc5684d469854ef59d091a9d62a754a85bd119858b",
                      gitSHA1: "a1f7a8d2045831b279624c0923f7fe91029e45ff"),
            ModelFile(path: "tokens.txt", size: 1_522, gitSHA1: "ef441805cc772d9bd256f9af6f33b7adf4886268"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Irish VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiIrish = ModelManifest(
        repo: "csukuangfj/vits-coqui-ga-cv",
        revision: "63fbec4e045cdb13098d6f8be0b078d0f907a8b4",
        family: .vits,
        name: "Coqui Irish",
        languages: ["ga"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_118,
                      sha256: "71892012cf9e7f15a6dd6ef304d199ec00c1200fb4cbda5cff2fb2e83652f4ea",
                      gitSHA1: "9f91c802270fc242a03bfcf3a32f5dfd01546643"),
            ModelFile(path: "tokens.txt", size: 1_410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Croatian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiCroatian = ModelManifest(
        repo: "csukuangfj/vits-coqui-hr-cv",
        revision: "35e858fc1fa52e118cf5982747be71d7d92a6042",
        family: .vits,
        name: "Coqui Croatian",
        languages: ["hr"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_043_321,
                      sha256: "da0c73f01aea70552aa4c09ec5f45106280fc913f16280ad989b545cf3a68cd9",
                      gitSHA1: "71f6d06f725bd18b152abf685e884c556008bc1f"),
            ModelFile(path: "tokens.txt", size: 1_760, gitSHA1: "6e0ffac4165f7d4f6a201d4d756fc627615ebb90"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Lithuanian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiLithuanian = ModelManifest(
        repo: "csukuangfj/vits-coqui-lt-cv",
        revision: "9479978f2889ca29fdada1b309a007f322ae63d6",
        family: .vits,
        name: "Coqui Lithuanian",
        languages: ["lt"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_032_571,
                      sha256: "91ae0e44fad586159d8460ec41a8e4d89f875ee7b4017fa2408d57413e685292",
                      gitSHA1: "fd7919dcbc10a7034522d300b3ba61711a1e5eab"),
            ModelFile(path: "tokens.txt", size: 1_564, gitSHA1: "02c62f2ac943c3be114f8b4f6613f990b9d3f4ea"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Latvian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiLatvian = ModelManifest(
        repo: "csukuangfj/vits-coqui-lv-cv",
        revision: "f38f2ec3989afccaa9bb44b657adef34424591e1",
        family: .vits,
        name: "Coqui Latvian",
        languages: ["lv"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_029_496,
                      sha256: "5bd54686a1e131bcbbc064a7d91659134cccde9455dba75248e8e17f336af4a2",
                      gitSHA1: "b742d52af28a11ab2cd0ab3965d4d15a13536cf9"),
            ModelFile(path: "tokens.txt", size: 1_508, gitSHA1: "a927b8cad172b0cbffe79e97b63a8cd430e82231"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Maltese VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiMaltese = ModelManifest(
        repo: "csukuangfj/vits-coqui-mt-cv",
        revision: "ba279994006ecbd3aaa7988c3b100c6f17e3c426",
        family: .vits,
        name: "Coqui Maltese",
        languages: ["mt"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_041_784,
                      sha256: "b883b0d6f662ce50fcbbf7313c447c872f18f80d7ed5d2988243e59149624349",
                      gitSHA1: "7a7366f97a685c8f09b7fe192dfd1e0161b4a4c3"),
            ModelFile(path: "tokens.txt", size: 1_732, gitSHA1: "3a946def78b15009d33af1f640a7e85886fb55bb"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Portuguese VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiPortuguese = ModelManifest(
        repo: "csukuangfj/vits-coqui-pt-cv",
        revision: "9092b0c5e3717b6c61ae563cfd98dc86cc536b3a",
        family: .vits,
        name: "Coqui Portuguese",
        languages: ["pt"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_024_123,
                      sha256: "fcc22bb219ccda42df47546d0e9ea7b078b9c5a2ebf90ef7ec589c995ecbc736",
                      gitSHA1: "1490e547e35a2e3e65f984db437ddaf87723093c"),
            ModelFile(path: "tokens.txt", size: 1_410, gitSHA1: "e7ba09def6c5f5a6e1ac0c82ca06845590544482"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Romanian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiRomanian = ModelManifest(
        repo: "csukuangfj/vits-coqui-ro-cv",
        revision: "af648d974de36d3df5b27f02211226263bdd2579",
        family: .vits,
        name: "Coqui Romanian",
        languages: ["ro"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_027_961,
                      sha256: "0b8082a16db60dff0a18d1c30ca0c66356e951e1b2c5204d5af4105467a98292",
                      gitSHA1: "a5c05192de5ec44d9d353043806c6f0aee9c5b2e"),
            ModelFile(path: "tokens.txt", size: 1_480, gitSHA1: "2120aacd5513f7d583a636ee39997bdd15bf7ec6"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Slovak VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiSlovak = ModelManifest(
        repo: "csukuangfj/vits-coqui-sk-cv",
        revision: "baff062cc144f737ef3c886ec5385744a756257f",
        family: .vits,
        name: "Coqui Slovak",
        languages: ["sk"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_039_479,
                      sha256: "e76880e89b9b72ced402276a8a7e850bee283a56364037b87dd4ef1ccc0a1b7b",
                      gitSHA1: "7fac2e0968f176ceff16cf8b79bc0cdc84957ec7"),
            ModelFile(path: "tokens.txt", size: 1_690, gitSHA1: "cae7fff41a427c800867b1c3f80768a6f3a53178"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Slovenian VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiSlovenian = ModelManifest(
        repo: "csukuangfj/vits-coqui-sl-cv",
        revision: "128e154cd95db3f3f0138d341fd028dd912e9e98",
        family: .vits,
        name: "Coqui Slovenian",
        languages: ["sl"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_026_426,
                      sha256: "308009ef5b939ed73d4e1b70c607761a5fd648cfb420325ce6832750f50efcc7",
                      gitSHA1: "46858165a315030e1d0cd9148544b2d4d7523144"),
            ModelFile(path: "tokens.txt", size: 1_452, gitSHA1: "b7307470e770e28d98066dec378b63b0c8e958b8"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )

    /// Coqui's Swedish VITS voice trained on Common Voice by Neon, reading letters directly.
    public static let coquiSwedish = ModelManifest(
        repo: "csukuangfj/vits-coqui-sv-cv",
        revision: "e1c955a9e04908d250d0b618fb336a2bb82f2b1e",
        family: .vits,
        name: "Coqui Swedish",
        languages: ["sv"],
        speakers: [],
        files: [
            ModelFile(path: "model.onnx", size: 71_030_264,
                      sha256: "58fea45d305c756c0f678f5fbc62826e6ad119dde53a32e3b382a28c557c6522",
                      gitSHA1: "5a37c6dd457c7a856376aac5e2b786b2432348fe"),
            ModelFile(path: "tokens.txt", size: 1_522, gitSHA1: "ef441805cc772d9bd256f9af6f33b7adf4886268"),
        ],
        license: "BSD-3-Clause",
        detail: "Coqui · Common Voice · one voice · 22 kHz"
    )


    // MARK: Models found by address

    /// The files of a repository the runtime needs: the model in its best variant, tokens, lexicons, voices and
    /// the rules for numbers and dates. Read-me files, scripts, samples, training checkpoints and espeak-ng data
    /// stay behind.
    public static func selectFiles(_ files: [ModelFile], family: ModelFamily) -> [ModelFile] {
        let usable = files.filter { !ModelRepoFiles.isEspeak($0.path) }
        // The best variant of each ONNX model.
        var best: [String: ModelFile] = [:]
        for file in usable where file.path.lowercased().hasSuffix(".onnx") {
            let base = ModelRepoFiles.variantBase(file.path)
            if let current = best[base], ModelRepoFiles.variantRank(current.path) <= ModelRepoFiles.variantRank(file.path) { continue }
            best[base] = file
        }
        let models = Set(best.values.map(\.path))
        return usable.filter { file in
            let path = file.path
            let lower = path.lowercased()
            let name = (lower as NSString).lastPathComponent
            if lower.hasSuffix(".onnx") { return models.contains(path) }
            if name == "tokens.txt" || (name.hasPrefix("lexicon") && name.hasSuffix(".txt")) { return true }
            if name.hasSuffix(".bin") && (name.hasPrefix("voice") || name == "unicode_indexer.bin") { return true }
            if family == .supertonic && name == "tts.json" { return true }
            if name.hasSuffix(".fst") || name.hasSuffix(".far") { return true }
            if lower.hasPrefix("dict/") { return true }
            if name.hasPrefix("license") || name.hasPrefix("licence") { return true }
            return false
        }
        .sorted { $0.path < $1.path }
    }

    /// A model from a repository's file list, when the files are of a kind the app runs. The languages are guessed
    /// from the repository name; the licence is the one its card names, when known.
    public static func makeManifest(repo: String, revision: String, files: [ModelFile], license: String = "") -> ModelManifest? {
        guard let family = ModelFamily.detect(paths: files.map(\.path), repo: repo) else { return nil }
        let chosen = selectFiles(files, family: family)
        guard !chosen.isEmpty else { return nil }
        return ModelManifest(repo: repo, revision: revision, family: family, name: displayName(repo: repo),
                             languages: languages(repo: repo), speakers: [], files: chosen, license: license,
                             detail: repo.split(separator: "/").first.map(String.init) ?? "")
    }

    /// "csukuangfj2/sherpa-onnx-supertonic-3-tts-int8-2026-05-11" → "Supertonic 3".
    static func displayName(repo: String) -> String {
        var name = String(repo.split(separator: "/").last ?? Substring(repo))
        for prefix in ["sherpa-onnx-", "sherpa-"] where name.lowercased().hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count))
        }
        var words = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        // A trailing date such as 2026-05-11 or 20260511 and variant tags say nothing to a reader; a version
        // number such as the 3 of "supertonic-3" stays.
        let isNumber = { (word: String, count: Int) in word.count == count && word.allSatisfy(\.isASCII) && word.allSatisfy(\.isNumber) }
        if words.count > 3, isNumber(words[words.count - 3], 4), isNumber(words[words.count - 2], 2), isNumber(words[words.count - 1], 2) {
            words.removeLast(3)
        } else if words.count > 1, let last = words.last, isNumber(last, 8) {
            words.removeLast()
        }
        words.removeAll { ["int8", "fp16", "fp32", "onnx", "tts"].contains($0.lowercased()) }
        guard !words.isEmpty else { return name }
        return words.map { word in
            word.count <= 2 && word.allSatisfy(\.isLetter) ? word.lowercased() : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// Two-letter language codes that appear as words of the repository name, such as "uk" in "vits-coqui-uk-mai".
    static func languages(repo: String) -> [String] {
        let name = String(repo.split(separator: "/").last ?? Substring(repo)).lowercased()
        let known = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier).filter { $0.count == 2 })
        var result: [String] = []
        for word in name.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." }).map(String.init)
        where word.count == 2 && known.contains(word) && !result.contains(word) {
            result.append(word)
        }
        return result
    }
}
