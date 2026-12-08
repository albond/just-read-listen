#if os(iOS) || os(macOS)
import Foundation
import NaturalLanguage
import Observation
import ReaderCore
import ReaderLayout
import SwiftUI
import Translation

/// Reading a book of text in another language, with Apple's translator on this device: whether it is
/// on for the book, the book's language and the language to translate into, whether the translator has them, and
/// the translated layer the reader shows (`ReaderModel.setTranslation`). Made only while Settings › Features has
/// "Translate books" on and the book is text; nothing is looked up or translated while the book's translation is
/// off. The choices for a book are kept on this device only, never in the library or sync, like the translations.
@Observable
final class TextTranslationModel {
    typealias State = PageTranslationModel.State

    @ObservationIgnored private weak var reader: ReaderModel?
    @ObservationIgnored private let settings: AppSettings

    /// Languages the translator has, one per language: the book's language is chosen from them too.
    private(set) var choices: [String] = []
    private(set) var state: State = .checking
    /// The book's translation is switched on.
    private(set) var isOn: Bool
    /// The book's language as chosen for it, nil for Automatic.
    private(set) var chosenSource: String?
    /// The language found in the book's text, for Automatic when the book names none.
    private(set) var detected: String?
    /// Set to show the system's prompt to download the languages (`TranslationDownloadHost`).
    var download: TranslationSession.Configuration?

    @ObservationIgnored private var languages: Task<Void, Never>?
    /// The last look asked for (`recheck`): each waits for the one before it, so two never show the book at once.
    @ObservationIgnored private var rechecking: Task<Void, Never>?
    /// Counts the looks asked for: a look that a newer one follows stops at its next step and leaves the rest to it.
    @ObservationIgnored private var asked = 0
    /// The languages the reader's translation was made for.
    @ObservationIgnored private var made: (source: String, target: String)?

    init(reader: ReaderModel, settings: AppSettings) {
        self.reader = reader
        self.settings = settings
        let kept = UITestMode.defaults.dictionary(forKey: Self.key(reader.bookID))
        isOn = kept?["on"] as? Bool ?? false
        chosenSource = kept?["source"] as? String
        reader.onTranslationLost { [weak self] in
            self?.made = nil
            self?.recheckSoon()
        }
    }

    private static func key(_ book: UUID) -> String { "reader.textTranslation." + book.uuidString }

    private func keep() {
        guard let reader else { return }
        var kept: [String: Any] = ["on": isOn]
        if let chosenSource { kept["source"] = chosenSource }
        UITestMode.defaults.set(kept, forKey: Self.key(reader.bookID))
    }

    // MARK: Choices

    func setOn(_ on: Bool) {
        isOn = on
        keep()
        recheckSoon()
    }

    func setSource(_ source: String?) {
        chosenSource = source
        keep()
        recheckSoon()
    }

    func setTarget(_ target: String) {
        settings.translateTo = target
        recheckSoon()
    }

    /// What Automatic means for the book: the language its file names, else the one its text is written in.
    var automaticSource: String? {
        if let named = reader?.content?.metadata.language, let match = PageTranslationLanguages.match(named, in: choices) { return match }
        return detected
    }

    var source: String? { chosenSource ?? automaticSource }

    /// The language translated into: the one chosen for comics and books alike, else the app's own language, else
    /// English.
    var target: String {
        let wanted = settings.translateTo.isEmpty ? (Bundle.main.preferredLocalizations.first ?? "en") : settings.translateTo
        return PageTranslationLanguages.match(wanted, in: choices) ?? PageTranslationLanguages.match("en", in: choices) ?? wanted
    }

    #if DEBUG
    /// UI tests translate with fixed words, whatever the simulator's translator has (`-uiTestTranslation fixed`).
    nonisolated private static let fixed = UITestMode.isOn && CommandLine.value(after: "-uiTestTranslation") == "fixed"
    nonisolated private static let pace = UITestMode.isOn ? CommandLine.value(after: "-uiTestTranslationPace").flatMap(Int.init) : nil
    #else
    nonisolated private static let fixed = false
    #endif

    // MARK: Checking

    private func loadLanguages() async {
        if languages == nil {
            languages = Task { choices = PageTranslationLanguages.choices(from: await PageTranslationLanguages.supported()) }
        }
        await languages?.value
    }

    /// Looks the languages up again and shows the translation, or the book as written: after the switch, a choice,
    /// a download. Nothing is looked up while the translation is off. The looks go one at a time, in the order asked,
    /// and only the latest choice is carried out: choices made in quick succession never leave an older one shown.
    func recheck() async {
        await recheckSoon().value
    }

    @discardableResult
    private func recheckSoon() -> Task<Void, Never> {
        asked += 1
        let mine = asked, before = rechecking
        let task = Task {
            await before?.value
            await check(mine)
        }
        rechecking = task
        return task
    }

    private func check(_ mine: Int) async {
        // A newer choice came in: its own look follows this one.
        guard mine == asked else { return }
        guard isOn else {
            made = nil
            await reader?.setTranslation(nil)
            return
        }
        await loadLanguages()
        guard mine == asked else { return }
        if Self.fixed, choices.isEmpty { choices = ["en", "uk", "de", "fr"] }
        guard !choices.isEmpty else {
            state = .checking
            return
        }
        if chosenSource == nil, automaticSource == nil, detected == nil, reader?.translated == nil { detected = detectLanguage() }
        guard let source else {
            state = .noLanguage
            await show(nil)
            return
        }
        let target = target
        if PageTranslationLanguages.family(source) == PageTranslationLanguages.family(target) {
            state = .sameLanguage
            await show(nil)
            return
        }
        if Self.fixed {
            state = .ready
            await show((source, target))
            return
        }
        let status = await PageTranslationLanguages.status(from: source, to: target)
        guard mine == asked else { return }
        state = switch status {
        case .installed: .ready
        case .supported: .needsDownload
        default: .unsupported
        }
        await show(state == .ready ? (source, target) : nil)
    }

    /// Shows the book in translation between these languages, or as written.
    private func show(_ languages: (source: String, target: String)?) async {
        guard let reader, let content = reader.content else { return }
        guard let languages else {
            made = nil
            await reader.setTranslation(nil)
            return
        }
        if let made, made.source == languages.source, made.target == languages.target, reader.translated != nil { return }
        made = languages
        let typography = settings.typography(ink: CGColor(gray: 0, alpha: 1), language: content.metadata.language)
        let layer = TranslatedContent(base: content, source: languages.source, target: languages.target,
                                      translator: translator(languages.source, languages.target),
                                      cache: cacheLocation(),
                                      joinsLine: Paginator.lineJoin(typography: typography))
        await reader.setTranslation(layer)
    }

    private func translator(_ source: String, _ target: String) -> any ParagraphTranslator {
        #if DEBUG
        if Self.fixed {
            let fixed = FixedParagraphTranslator(target: target)
            return Self.pace.map { PacedParagraphTranslator(inner: fixed, pace: .milliseconds($0)) } ?? fixed
        }
        #endif
        return SystemParagraphTranslator(source: source, target: target)
    }

    /// The book's translations, in the app's caches: never in the library, never synced; the system may empty it and
    /// they are made again. The store keeps each language pair in a folder of its own inside it.
    private func cacheLocation() -> TranslationCacheLocation? {
        guard let reader else { return nil }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TextTranslations", isDirectory: true)
            .appendingPathComponent(reader.bookID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return TranslationCacheLocation(folder: folder)
    }

    /// The language of the text on screen, as one of the translator's.
    private func detectLanguage() -> String? {
        guard let reader else { return nil }
        var sample = ""
        for block in reader.blocks {
            sample += block.plainText + " "
            if sample.utf16.count > 4000 { break }
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let found = recognizer.dominantLanguage?.rawValue else { return nil }
        return PageTranslationLanguages.match(found, in: choices)
    }

    /// Shows the system's prompt to download the book's languages.
    func requestDownload() {
        guard let source else { return }
        let to = Locale.Language(identifier: target), from = Locale.Language(identifier: source)
        if var asked = download, asked.source == from, asked.target == to {
            asked.invalidate()
            download = asked
        } else {
            download = TranslationSession.Configuration(source: from, target: to)
        }
    }
}

/// The Translate menu of a book of text, in More: the same menu as a book of pictures has (`TranslateMenu`).
struct TextTranslateMenu: View {
    let translation: TextTranslationModel

    var body: some View {
        TranslateMenu(isOn: Binding(get: { translation.isOn }, set: { translation.setOn($0) }),
                      source: Binding(get: { translation.chosenSource }, set: { translation.setSource($0) }),
                      target: Binding(get: { translation.target }, set: { translation.setTarget($0) }),
                      sourceChoices: translation.choices, targetChoices: translation.choices,
                      automaticSource: translation.automaticSource, state: translation.state,
                      requestDownload: { translation.requestDownload() })
    }
}

/// The system's prompt to download the book's languages, shown when the reader asks for it in the Translate menu.
struct TextTranslationDownloadHost: ViewModifier {
    let translation: TextTranslationModel?

    func body(content: Content) -> some View {
        content.translationTask(translation?.download) { session in
            // The system hands the session to this closure alone.
            nonisolated(unsafe) let session = session
            try? await session.prepareTranslation()
            await translation?.recheck()
        }
    }
}

#if DEBUG
/// The fixed translations of the UI tests (`FixedPageTranslator`) for the paragraphs of a book.
nonisolated struct FixedParagraphTranslator: ParagraphTranslator {
    /// The language translated into: into any but Ukrainian each translation starts with it ("[de] "), so the tests
    /// can tell which language the text on screen is in.
    let target: String
    let identity = "fixed/2"

    @concurrent func translate(_ texts: [String], each: @escaping @Sendable @concurrent (Int, String) async -> Void) async throws {
        let target = target
        try await FixedPageTranslator().translate(texts) { index, text in
            await each(index, target == "uk" ? text : text.replacingOccurrences(of: "Переклад: ", with: "[\(target)] "))
        }
    }
}

/// Hands each translation on a pause after the one before (`-uiTestTranslationPace <milliseconds>`), so the UI tests
/// can picture paragraphs waiting for theirs.
nonisolated struct PacedParagraphTranslator: ParagraphTranslator {
    let inner: any ParagraphTranslator
    let pace: Duration
    var identity: String { inner.identity }

    @concurrent func translate(_ texts: [String], each: @escaping @Sendable @concurrent (Int, String) async -> Void) async throws {
        let pace = pace
        try await inner.translate(texts) { index, text in
            try? await Task.sleep(for: pace)
            await each(index, text)
        }
    }
}
#endif
#endif
