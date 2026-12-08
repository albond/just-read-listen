import Library
import ReaderCore
import SwiftUI

/// A viewed file in the usual reader, or the list to pick from when the file held several books. The reader sees
/// the viewer's own library, and no sync and no statistics, so nothing of the file reaches the shelf.
/// "Add to Library" brings the book in with its place, bookmarks and notes.
struct ViewerReader: View {
    let session: ViewerSession
    /// The real library, which "Add to Library" imports into.
    let library: LibraryStore
    /// Leaves the viewer: the cover is put away, or the window closed.
    let close: () -> Void

    @Environment(AppSettings.self) private var settings
    @State private var adding = false
    /// Received files the library lacks, asked about on closing: add, keep a copy, or discard.
    @State private var asking: [URL]?
    /// The memory of places in viewed files is full: the reader is told, and only the reader forgets.
    @State private var placesFull = false
    /// The widest the progress gets: a comfortable line of the file's name, growing with the text.
    @ScaledMetric(relativeTo: .body) private var measure = 280

    var body: some View {
        NavigationStack {
            content
        }
        .environment(session.store)
        .environment(nil as SyncCenter?)
        .environment(nil as ReadingStats?)
        .tint(settings.accent.tint)
        .preferredColorScheme(session.bookID == nil ? settings.appLook.colorScheme
                                                    : settings.readerTheme.colorScheme ?? settings.appLook.colorScheme)
        // Every change to the place or the marks is kept at once: the app can be ended while the file is open.
        .onChange(of: session.store.books) { session.remember() }
        .task {
            if session.state == .preparing { await session.prepare() }
            placesFull = ViewerPlaces.shared.isFull
        }
        .confirmationDialog("Keep a copy of this file?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible) {
            if session.state == .ready { Button("Add to Library") { addAll() } }
            Button("Keep a Copy") { close() }
            Button("Discard", role: .destructive) {
                for url in asking ?? [] { try? ReceivedBox.app.discard(url) }
                close()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It came from another app and isn't in your library. Kept copies are in Settings, under Library, Received Files. A discarded one can be put back there for 30 days.")
        }
        .alert("Places are full", isPresented: $placesFull) {
            Button("Forget the Oldest") { ViewerPlaces.shared.forgetOldest(keeping: Self.placesAfterForgetting) }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Places, bookmarks and notes are kept for up to \(ViewerPlaces.shared.limit) files you only opened, and nothing is forgotten until you say so.")
        }
    }

    /// How many places are left after "Forget the Oldest".
    static var placesAfterForgetting: Int { ViewerPlaces.shared.limit - ViewerPlaces.shared.limit / 10 }

    /// Leaves the viewer; a received file the library lacks is asked about first, and kept until the reader says.
    private func requestClose() {
        session.remember()
        Task {
            let ask = await library.receivedFilesToAsk(session.sources)
            if ask.isEmpty { close() } else { asking = ask }
        }
    }

    /// "Add to Library" from the closing question: every book of the viewer, with what was done in it.
    private func addAll() {
        if session.books.count == 1, let id = session.books.first?.id { return add(id) }
        guard !adding else { return }
        adding = true
        let grouping = settings.grouping
        let items = session.books.compactMap { book in session.storedFile(of: book.id).map { (book.id, $0) } }
        Task {
            session.remember()
            let (book, report) = await library.addViewed(items.map(\.1), grouping: grouping)
            // Only a book the library took in hands its marks over; one it skipped keeps them in the viewer.
            for (id, file) in items where book != nil {
                if await library.holdsVerifiedCopy(of: file.url) { session.added(id) }
            }
            adding = false
            ViewerHub.shared.announce(AddedFromViewer(book: book, report: report, grouping: grouping))
            close()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch session.state {
        case .preparing:
            VStack(spacing: 16) {
                if let progress = session.store.importProgress {
                    ProgressView(value: progress.fraction) { Text(progress.name).lineLimit(1) }
                        .frame(maxWidth: measure)
                        .padding(.horizontal)
                } else {
                    ProgressView()
                }
                Button("Cancel", action: requestClose).buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let reason):
            ContentUnavailableView {
                Label("Can't open this file", systemImage: "doc.questionmark")
            } description: {
                Text(reason)
            } actions: {
                Button("Close", action: requestClose).buttonStyle(.bordered)
            }
        case .ready:
            if let id = session.bookID, session.store.book(id) != nil {
                ReaderView(bookID: id, prepared: nil, close: leaveBook)
                    .id(id)
                    .toolbar {
                        ToolbarItem(placement: .navigation) {
                            Button("Add to Library", systemImage: "plus.rectangle.on.rectangle") { add(id) }
                                .disabled(adding)
                                .barTint()
                                .accessibilityIdentifier("viewerAddToLibrary")
                        }
                    }
            } else {
                ViewerPicker(session: session, close: requestClose)
            }
        }
    }

    /// Back from a book: to the list when there were several, else out of the viewer.
    private func leaveBook() {
        session.remember()
        if session.hasChoice { session.bookID = nil } else { requestClose() }
    }

    /// Imports the book into the library with what was done in it here, then the shelf takes over.
    private func add(_ id: Book.ID) {
        guard !adding, let file = session.storedFile(of: id), let marks = session.marks(of: id) else { return }
        adding = true
        let grouping = settings.grouping
        Task {
            let (book, report) = await library.addViewed(file.url, name: file.name, marks: marks, grouping: grouping)
            if book != nil { session.added(id) }
            adding = false
            ViewerHub.shared.announce(AddedFromViewer(book: book, report: report, grouping: grouping))
            close()
        }
    }
}

/// The books of an archive or of several files opened together: tap one to read it.
struct ViewerPicker: View {
    let session: ViewerSession
    let close: () -> Void
    /// A cover's height in the list, growing with the title beside it; its width follows the cover's shape.
    @ScaledMetric(relativeTo: .body) private var coverHeight = 64

    var body: some View {
        List(session.books) { book in
            Button {
                session.bookID = book.id
            } label: {
                HStack(spacing: 12) {
                    CoverView(book: book, showsText: false, showsRibbon: false, showsCloud: false)
                        .frame(height: coverHeight)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).font(.body.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(2)
                        if !book.author.isEmpty {
                            Text(book.author).font(.callout).foregroundStyle(Palette.ink2).lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(.pressable)
        }
        .navigationTitle("Choose a Book")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close", action: close).sheetBarButton() }
        }
        .accessibilityIdentifier("viewerPicker")
    }
}
