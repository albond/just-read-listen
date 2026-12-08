/// The languages the app ships translated, besides its base language, English. Every string of every catalog
/// must be translated into each of them (the coverage test checks it). Anyone may add another language, or
/// correct one of these, with a language pack (`LanguagePack`).
public enum ShippedLanguages {
    public static let base = "en"

    public static let all: [String] = [
        "ar", "ca", "cs", "da", "de", "el", "es", "es-419", "fi", "fr", "he", "hi", "hr", "hu", "id", "it",
        "ja", "ko", "ms", "nb", "nl", "pl", "pt-BR", "pt-PT", "ro", "sk", "sl", "sv", "th", "tr", "uk", "vi",
        "zh-Hans", "zh-Hant",
    ]
}
