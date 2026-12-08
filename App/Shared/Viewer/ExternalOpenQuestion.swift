import ImageIO
import Library
import ReaderCore
import SwiftUI

/// Files handed to the app from outside, collected for a moment so that several opened together get one question,
/// then routed by `ExternalOpenRouter`.
@MainActor
@Observable
final class ExternalOpener {
    /// The files waiting for an answer.
    struct Question: Identifiable {
        let id = UUID()
        let files: [ExternalFile]
        /// Library books some of the files already are.
        let known: [Book.ID]
    }

    /// Files of books in Recently Deleted: put the books back, or just open the files.
    struct RestoreQuestion: Identifiable {
        let id = UUID()
        let books: [Book.ID]
        let files: [ExternalFile]
    }

    /// The question on screen.
    var question: Question?
    /// "Restore from Recently Deleted?" on screen.
    var restore: RestoreQuestion?
    /// The viewer shown over the shelf (iPhone and iPad; the Mac opens a window instead).
    var viewer: ViewerSession?
    /// True while the files are being looked at, before the question.
    private(set) var looking = false

    @ObservationIgnored private var pending: [URL] = []
    /// The library received files are checked against before their Inbox copies go.
    private static weak var library: LibraryStore?
    @ObservationIgnored private var gathering: Task<Void, Never>?

    var preference: ExternalOpenPreference { ExternalOpenPreference() }

    /// Puts a received file in place when it is a missing file of a live library book, checked by its hash (AirDrop
    /// from the device that holds it): that book then opens directly, with no question and no
    /// second book. Nil without sync.
    @ObservationIgnored var fill: ((URL) async -> Book.ID?)?

    /// Takes one file; files that come within a moment of each other are routed together. The route is handed
    /// over with the files it is about.
    func receive(_ url: URL, store: LibraryStore, then route: @escaping (ExternalOpenRoute, [URL]) -> Void) {
        guard url.isFileURL else { return }
        Self.library = store
        pending.append(url)
        gathering?.cancel()
        gathering = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            // A copy the system put in the app's Inbox moves to `Viewer/Received`, where it is kept until the
            // library holds it or the reader discards it.
            let urls = ReceivedBox.app.adopt(pending, from: ReceivedFiles.systemInboxes)
            pending = []
            looking = true
            // The same file received again leaves one copy in the Inbox, the one in hand now.
            await ReceivedFiles.removeDuplicateCopies(of: urls)
            if let fill { for url in urls { _ = await fill(url) } }
            let files = await store.describeExternal(urls)
            looking = false
            route(ExternalOpenRouter.route(files, choice: preference.choice), urls)
        }
    }

    /// The answer to the question; `remember` makes it the setting for the files that come later.
    func answer(_ choice: ExternalOpenChoice, remember: Bool) -> ExternalOpenRoute {
        guard let question else { return .nothing }
        self.question = nil
        if remember { preference.choice = choice }
        return ExternalOpenRouter.answer(choice, for: question.files)
    }

    /// Removes the copies the system put in the app's own Inbox, but only those whose very bytes the library now
    /// holds in a stored file on this device. A copy the library does not hold (cancelled, only viewed, refused,
    /// failed, unreadable, an archive) is kept: on iPhone it may be the only copy of a book that came by AirDrop or
    /// Mail. Files outside the app's Inbox, like the originals the Mac opens in place, are never touched.
    static func removeInboxCopies(_ urls: [URL]) {
        guard let library, !urls.isEmpty else { return }
        Task { await library.removeReceivedCopies(urls) }
    }
}

/// "Add to Library or just open?" on a plain card over the dimmed shelf: the book's cover and title when they
/// were quick to read, the two answers, Cancel, and "Remember my choice".
struct ExternalOpenCard: View {
    let question: ExternalOpener.Question
    let answer: (ExternalOpenChoice, Bool) -> Void
    let cancel: () -> Void
    @State private var remember = false
    /// The card's widest: a comfortable line of its text, growing with it; a narrower window makes it narrower.
    @ScaledMetric(relativeTo: .body) private var measure = 380
    /// The cover's height, growing with the headline beside it; its width follows the picture.
    @ScaledMetric(relativeTo: .title3) private var coverHeight = 92
    #if os(tvOS)
    /// The remote's focus starts on Add to Library.
    @FocusState private var addFocused: Bool
    #endif

    private var headline: String {
        let files = question.files
        if files.count == 1 { return files[0].displayTitle }
        return String(localized: "\(files.count) files")
    }

    private var detail: String? {
        let files = question.files
        if files.count == 1 {
            let file = files[0]
            if case .archive(let books) = file.kind {
                return books == 1 ? String(localized: "An archive with one book") : String(localized: "An archive with \(books) books")
            }
            if let author = file.author, !author.isEmpty { return author }
            return file.title == nil ? nil : file.name
        }
        return files.prefix(3).map(\.displayTitle).joined(separator: ", ") + (files.count > 3 ? "…" : "")
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
                .onTapGesture(perform: cancel)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    if question.files.count == 1, let image = question.files[0].cover.flatMap(Self.image) {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: coverHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline).font(.title3.weight(.semibold)).lineLimit(3)
                        if let detail { Text(detail).font(.callout).foregroundStyle(Palette.ink2).lineLimit(2) }
                    }
                }
                Text(question.files.count == 1 ? "Add this book to your library, or just read it?"
                                               : "Add these books to your library, or just read them?")
                    .font(.body).fixedSize(horizontal: false, vertical: true)
                if !question.known.isEmpty {
                    Text(question.known.count == 1 ? "One of the files is already in your library."
                                                   : "\(question.known.count) of the files are already in your library.")
                        .font(.footnote).foregroundStyle(Palette.ink2)
                }
                Toggle("Remember my choice", isOn: $remember)
                    .font(.callout)
                VStack(spacing: 10) {
                    Button { answer(.add, remember) } label: {
                        Text("Add to Library").font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .primaryActionStyle()
                    .keyboardShortcut(.defaultAction)
                    #if os(tvOS)
                    .focused($addFocused)
                    #endif
                    Button { answer(.view, remember) } label: {
                        Text("Just Open").font(.body.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    Button("Cancel", role: .cancel, action: cancel)
                        .buttonStyle(.borderless)
                        .frame(maxWidth: .infinity)
                        .keyboardShortcut(.cancelAction)
                }
                .controlSize(.large)
                .padding(.top, 4)
                if remember {
                    Text("Change it later in Settings, under Library.")
                        .font(.footnote).foregroundStyle(Palette.ink2)
                }
            }
            .padding(22)
            .frame(maxWidth: measure)
            .background(Color(light: 0xFFFFFF, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
            .padding(24)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityIdentifier("externalOpenQuestion")
        }
        #if os(tvOS)
        // Back is Cancel, as Escape is.
        .takesRemote($addFocused, back: cancel)
        #endif
    }

    static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
