#if !os(tvOS)
import ImagePlayground
#endif
import Library
import SwiftUI
#if !os(tvOS)
// The Translation framework predates strict concurrency: the session `.translationTask` hands over is used only
// inside that task, on the main actor. visionOS has no translator, so the title goes to Image Playground as it is.
#if !os(visionOS)
@preconcurrency import Translation
#endif
#endif

/// Where "Create a cover with Image Playground" is, from the press of the button until the sheet closes.
enum CoverPlaygroundPhase: Equatable {
    case idle
    /// Deciding whether the title needs translating; a moment.
    case preparing
    /// The title and author are being translated to English for the prompt (the system may first offer to
    /// download the language).
    case translating
    /// Image Playground is up.
    case open

    var isBusy: Bool { self != .idle }
}

#if os(tvOS)
/// Apple TV has no Image Playground: the button is not shown and the sheet never opens.
struct CoverPlaygroundButton: View {
    @Binding var phase: CoverPlaygroundPhase
    var body: some View { EmptyView() }
}

struct CoverPlayground: ViewModifier {
    @Binding var phase: CoverPlaygroundPhase
    let title: String
    let author: String
    let done: (Data) -> Void

    func body(content: Content) -> some View { content }
}
#else
/// "Create a cover" appears only where the system can make pictures on the device (Image Playground).
struct CoverPlaygroundButton: View {
    @Binding var phase: CoverPlaygroundPhase
    @Environment(\.supportsImagePlayground) private var supported

    var body: some View {
        if supported {
            // Translating and bringing up Image Playground take a few seconds: until it closes, the button says
            // what it is doing and can't be pressed again.
            Button { phase = .preparing } label: {
                switch phase {
                case .idle:
                    Label("Create a cover with Image Playground", systemImage: "apple.image.playground")
                case .translating:
                    working("Translating the title…")
                case .preparing, .open:
                    working("Opening Image Playground…")
                }
            }
            .disabled(phase.isBusy)
            .animation(.default, value: phase)
        }
    }

    private func working(_ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            ProgressView().controlSize(.small)
        }
    }
}

/// The system's own picture maker, started from the book's title and author. The picture is made on the device.
/// A title in a script Image Playground doesn't take (Cyrillic, say) is translated to English on the device first, for the
/// prompt only: the book keeps its own title. When it can't be translated, Image Playground isn't opened and the book keeps
/// its cover. The picture that comes back is cropped to a 2:3 portrait.
struct CoverPlayground: ViewModifier {
    @Binding var phase: CoverPlaygroundPhase
    let title: String
    let author: String
    let done: (Data) -> Void

    @State private var concepts: [ImagePlaygroundConcept] = []
    #if !os(visionOS)
    /// Set to start a translation; `.translationTask` runs it, offering the language download when needed.
    @State private var translation: TranslationSession.Configuration?
    #endif
    /// The title couldn't be translated, so Image Playground wasn't opened and the cover stays.
    @State private var untranslated = false

    private static let english = Locale.Language(identifier: "en")

    func body(content: Content) -> some View {
        content
            .imagePlaygroundSheet(isPresented: sheetShown, concepts: concepts) { url in
                guard let data = try? Data(contentsOf: url) else { return }
                Task {
                    let cover = await Task.detached(priority: .userInitiated) {
                        CoverPrompt.cover(fromGenerated: data)
                    }.value
                    // Not a picture: the book keeps the cover it has.
                    if let cover { done(cover) }
                }
            }
            .modifier(PortraitPictureSize())
            #if !os(visionOS)
            .translationTask(translation) { session in await translate(with: session) }
            #endif
            .onChange(of: phase) { _, new in
                if new == .preparing { Task { await prepare() } }
            }
            .alert("The title couldn't be translated", isPresented: $untranslated) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Image Playground needs the title in a language it knows. The cover stays as it is.")
            }
    }

    private var sheetShown: Binding<Bool> {
        Binding(get: { phase == .open }, set: { shown in if !shown, phase == .open { phase = .idle } })
    }

    /// Opens Image Playground straight away, or starts a translation first.
    private func prepare() async {
        #if os(visionOS)
        // No translator here: a title Image Playground takes opens it, any other keeps its cover.
        finish(translated: [:])
        #else
        guard CoverPrompt.plan(title: title, author: author) == .translate else { return finish(translated: [:]) }
        // The translator tells the language itself and says whether it can translate it to English.
        let text = CoverPrompt.languageText(title: title, author: author)
        let status = (try? await LanguageAvailability().status(for: text, to: Self.english)) ?? .unsupported
        // Nothing to translate with.
        guard status != .unsupported else { return finish(translated: [:]) }
        phase = .translating
        translation = TranslationSession.Configuration(source: nil, target: Self.english)
        #endif
    }

    #if !os(visionOS)
    private func translate(with session: TranslationSession) async {
        defer { translation = nil }
        guard phase == .translating else { return }
        // Only the parts Image Playground doesn't take go to the translator.
        let parts = CoverPrompt.partsToTranslate(title: title, author: author)
        var requests: [TranslationSession.Request] = []
        for part in CoverPrompt.Part.allCases {
            if let text = parts[part] { requests.append(.init(sourceText: text, clientIdentifier: part.rawValue)) }
        }
        do {
            let responses = try await session.translations(from: requests)
            var english: [CoverPrompt.Part: String] = [:]
            for response in responses {
                guard let part = response.clientIdentifier.flatMap(CoverPrompt.Part.init(rawValue:)) else { continue }
                english[part] = response.targetText
            }
            finish(translated: english)
        } catch {
            // Declined download, no network for it, or an unsupported pair.
            finish(translated: [:])
        }
    }
    #endif

    /// Opens Image Playground with what it takes, or, without a title it takes, keeps the cover and says why.
    private func finish(translated: [CoverPrompt.Part: String]) {
        guard phase.isBusy else { return }
        switch CoverPrompt.outcome(title: title, author: author, translated: translated) {
        case let .generate(title, author):
            concepts = CoverPrompt.concepts(title: title, author: author).map { .text($0) }
            phase = .open
        case .keepCover:
            phase = .idle
            untranslated = true
        }
    }
}

/// Asks Image Playground for a 2:3 portrait picture where the system can make one of a chosen size (OS 27);
/// elsewhere the square picture is cropped after.
private struct PortraitPictureSize: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, visionOS 27, *) {
            content.imagePlaygroundOptions(Self.options)
        } else {
            content
        }
    }

    @available(iOS 27, macOS 27, visionOS 27, *)
    private static var options: ImagePlaygroundOptions {
        var options = ImagePlaygroundOptions()
        options.sizeSpecification = .closest(to: CGSize(width: 1024, height: 1536))
        return options
    }
}
#endif
