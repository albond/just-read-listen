import Library
import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

/// What the reader shows while a book's file is on another device, or nowhere known:
/// the device it is asked of and what that device is doing about it ("Getting it from Mac…", "iPhone is on cellular:
/// waiting for Wi-Fi", "Waiting for iPad: open Just Read there"), with AirDrop as the other way; or, when no device
/// or store holds it, where it was last seen and the ways to find it here. The book opens by itself once the file
/// arrives.
struct MissingFileView: View {
    let bookID: Book.ID
    let step: OpenRoute.Step
    /// "Last seen on iPhone, 12 Oct.", for a book nobody holds.
    let lastSeen: String?
    /// The words the files' setup gives, for a store not set up here.
    let setUpHint: String?
    /// The file came: the reader opens the book.
    let arrived: () -> Void
    let close: () -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(SyncCenter.self) private var sync
    @Environment(WatchedFolders.self) private var watched: WatchedFolders?
    @State private var problem: String?
    @State private var choosing = false
    @State private var finding = false

    var body: some View {
        content
            // The files came (from the other device, AirDrop or a file chosen here): the book opens.
            .onChange(of: sync.notDownloaded.contains(bookID)) { _, missing in if !missing { arrived() } }
            // Apple TV has no Files to choose from.
            #if !os(tvOS)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
                guard case .success(let url) = result else { return }
                Task { await take(url) }
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .ask(let holder, let setUp):
            let name = holder.name.isEmpty ? SyncCenter.kindName(holder.kind) : holder.name
            let waiting = sync.isRequested(bookID)
            ContentUnavailableView {
                Label(SyncCenter.holderLine(holder), systemImage: SyncCenter.kindImage(holder.kind))
            } description: {
                // Apple TV takes no AirDrop.
                #if !os(tvOS)
                Text("Or send it from \(name) with AirDrop.")
                #endif
                if setUp, let setUpHint { Text(setUpHint) }
                if let problem { Text(problem).foregroundStyle(.red) }
            } actions: {
                if waiting {
                    Button("Stop Waiting") { Task { if let book = store.book(bookID) { await sync.cancelRequest(book) } } }
                } else {
                    Button("Get It from \(name)") { ask() }.buttonStyle(.borderedProminent)
                }
                Button("Back to Shelf") { close() }
            }
        default:
            ContentUnavailableView {
                Label("No copy of this file is known.", systemImage: "questionmark.folder")
            } description: {
                if let lastSeen { Text(lastSeen) }
                if let problem { Text(problem).foregroundStyle(.red) }
            } actions: {
                if let watched, !watched.folders.isEmpty {
                    Button("Find in Watched Folders") { find(in: watched) }
                        .buttonStyle(.borderedProminent)
                        .disabled(finding)
                }
                #if !os(tvOS)
                Button("Choose the File…") { choosing = true }
                #endif
                Button("Remove", role: .destructive) {
                    // To Recently Deleted, like a Remove on the shelf.
                    store.remove([bookID])
                    close()
                }
                Button("Back to Shelf") { close() }
            }
        }
    }

    private func ask() {
        guard let book = store.book(bookID) else { return }
        problem = nil
        Task {
            do { try await sync.request(book, open: false) } catch { problem = sync.describe(error) }
        }
    }

    /// A file chosen here fills the book only when its bytes are this book's file.
    private func take(_ url: URL) async {
        problem = nil
        if await sync.fill(from: url, only: bookID) == nil {
            problem = String(localized: "That file is not this book.")
        }
    }

    private func find(in watched: WatchedFolders) {
        guard let book = store.book(bookID) else { return }
        problem = nil
        finding = true
        let sizes = Set(book.files.filter { $0.visibleCount > 0 && !store.hasLocalFile($0) }.map(\.byteCount))
        Task {
            defer { finding = false }
            let found = await watched.find(sizes: sizes) { url in await sync.fill(from: url, only: bookID) }
            if found == nil { problem = String(localized: "Not found in the watched folders.") }
        }
    }
}
