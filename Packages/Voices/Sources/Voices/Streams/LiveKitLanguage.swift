// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Upstream notice: Copyright 2023 LiveKit, Inc.
// Source: livekit-agents/livekit/agents/language.py (LanguageCode, _normalize_language) and _language_data.py.

import Foundation

/// `LanguageCode`: a language code or name normalized to BCP-47 ("english" → "en", "en_us" → "en-US").
public struct LiveKitLanguageCode: Sendable, Hashable, CustomStringConvertible {
    /// The normalized code, as the `str` value upstream.
    public let code: String

    public init(_ code: String) { self.code = Self.normalize(code) }

    public var description: String { code }

    /// `.language`: the base code, ISO 639-1 when possible ("en" from "en-US", "zh" from "cmn-Hans-CN").
    public var language: String {
        let base = String(code.split(separator: "-", omittingEmptySubsequences: false).first ?? "")
        if let mapped = Self.iso639_3To1[base], let mapped { return mapped }
        return base
    }

    /// `.region`: the first two-letter subtag after the language.
    public var region: String? {
        code.split(separator: "-", omittingEmptySubsequences: false).dropFirst().first { $0.count == 2 }.map(String.init)
    }

    /// `.iso`: the ISO 639-1 base with the region ("zh-CN" from "cmn-Hans-CN").
    public var iso: String { region.map { "\(language)-\($0)" } ?? language }

    /// `_normalize_language`. Python's `str.strip()` and `lower()` are matched with the ported helpers.
    static func normalize(_ code: String) -> String {
        let lowered = PyString.strip(code).lowercased()
        if let name = languageNamesToCode[lowered] { return name }
        if let mapped = iso639_3To1[lowered] { return mapped ?? lowered }
        let parts = lowered.replacingOccurrences(of: "_", with: "-").split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 2 {
            var normalized = [parts[0]]
            for part in parts.dropFirst() {
                // `str.capitalize()`: the first character upper case, the rest lower
                normalized.append(part.unicodeScalars.count == 4 ? part.prefix(1).uppercased() + part.dropFirst().lowercased() : part.uppercased())
            }
            return normalized.joined(separator: "-")
        }
        return lowered
    }

    /// `ISO_639_3_TO_1`.
    public static let iso639_3To1: [String: String?] = [
        "afr": "af",
        "amh": "am",
        "ara": "ar",
        "hye": "hy",
        "asm": "as",
        "ast": nil,
        "aze": "az",
        "bel": "be",
        "ben": "bn",
        "bos": "bs",
        "bul": "bg",
        "mya": "my",
        "yue": nil,
        "cat": "ca",
        "ceb": nil,
        "cmn": "zh",
        "nya": "ny",
        "hrv": "hr",
        "ces": "cs",
        "dan": "da",
        "nld": "nl",
        "eng": "en",
        "est": "et",
        "fil": nil,
        "fin": "fi",
        "fra": "fr",
        "ful": "ff",
        "glg": "gl",
        "lug": "lg",
        "kat": "ka",
        "deu": "de",
        "ell": "el",
        "guj": "gu",
        "hau": "ha",
        "heb": "he",
        "hin": "hi",
        "hun": "hu",
        "isl": "is",
        "ibo": "ig",
        "ind": "id",
        "gle": "ga",
        "ita": "it",
        "jpn": "ja",
        "jav": "jv",
        "kea": nil,
        "kan": "kn",
        "kaz": "kk",
        "khm": "km",
        "kor": "ko",
        "kur": "ku",
        "kir": "ky",
        "lao": "lo",
        "lav": "lv",
        "lin": "ln",
        "lit": "lt",
        "luo": nil,
        "ltz": "lb",
        "mkd": "mk",
        "msa": "ms",
        "mal": "ml",
        "mlt": "mt",
        "zho": "zh",
        "mri": "mi",
        "mar": "mr",
        "mon": "mn",
        "nep": "ne",
        "nso": nil,
        "nor": "no",
        "oci": "oc",
        "ori": "or",
        "pus": "ps",
        "fas": "fa",
        "pol": "pl",
        "por": "pt",
        "pan": "pa",
        "ron": "ro",
        "rus": "ru",
        "srp": "sr",
        "sna": "sn",
        "snd": "sd",
        "slk": "sk",
        "slv": "sl",
        "som": "so",
        "spa": "es",
        "swa": "sw",
        "swe": "sv",
        "tam": "ta",
        "tgk": "tg",
        "tel": "te",
        "tha": "th",
        "tur": "tr",
        "ukr": "uk",
        "umb": nil,
        "urd": "ur",
        "uzb": "uz",
        "vie": "vi",
        "cym": "cy",
        "wol": "wo",
        "xho": "xh",
        "zul": "zu",
    ]

    /// `LANGUAGE_NAMES_TO_CODE`.
    public static let languageNamesToCode: [String: String] = [
        "afrikaans": "af",
        "albanian": "sq",
        "amharic": "am",
        "arabic": "ar",
        "armenian": "hy",
        "azerbaijani": "az",
        "basque": "eu",
        "belarusian": "be",
        "bengali": "bn",
        "bosnian": "bs",
        "bulgarian": "bg",
        "burmese": "my",
        "catalan": "ca",
        "chinese": "zh",
        "croatian": "hr",
        "czech": "cs",
        "danish": "da",
        "dutch": "nl",
        "english": "en",
        "estonian": "et",
        "finnish": "fi",
        "french": "fr",
        "galician": "gl",
        "georgian": "ka",
        "german": "de",
        "greek": "el",
        "gujarati": "gu",
        "hausa": "ha",
        "hebrew": "he",
        "hindi": "hi",
        "hungarian": "hu",
        "icelandic": "is",
        "indonesian": "id",
        "irish": "ga",
        "italian": "it",
        "japanese": "ja",
        "javanese": "jv",
        "kannada": "kn",
        "kazakh": "kk",
        "khmer": "km",
        "korean": "ko",
        "kurdish": "ku",
        "kyrgyz": "ky",
        "lao": "lo",
        "latvian": "lv",
        "lingala": "ln",
        "lithuanian": "lt",
        "luxembourgish": "lb",
        "macedonian": "mk",
        "malay": "ms",
        "malayalam": "ml",
        "maltese": "mt",
        "maori": "mi",
        "marathi": "mr",
        "mongolian": "mn",
        "nepali": "ne",
        "norwegian": "no",
        "occitan": "oc",
        "oriya": "or",
        "pashto": "ps",
        "persian": "fa",
        "polish": "pl",
        "portuguese": "pt",
        "punjabi": "pa",
        "romanian": "ro",
        "russian": "ru",
        "serbian": "sr",
        "shona": "sn",
        "sindhi": "sd",
        "slovak": "sk",
        "slovene": "sl",
        "slovenian": "sl",
        "somali": "so",
        "spanish": "es",
        "swahili": "sw",
        "swedish": "sv",
        "tagalog": "tl",
        "tamil": "ta",
        "tajik": "tg",
        "telugu": "te",
        "thai": "th",
        "turkish": "tr",
        "ukrainian": "uk",
        "urdu": "ur",
        "uzbek": "uz",
        "vietnamese": "vi",
        "welsh": "cy",
        "wolof": "wo",
        "xhosa": "xh",
        "yoruba": "yo",
        "zulu": "zu",
    ]
}
