#if os(macOS)
import Library
import SwiftUI

/// On the Mac, "Just Open" reads the file in a window of its own, apart from the library window. The window
/// finds its viewer by id in `ViewerHub`; one brought back after a relaunch has none and is not restored.
struct ViewerScene: Scene {
    static let windowID = "viewer"

    let library: LibraryStore
    let settings: AppSettings
    let watched: WatchedFolders
    let lock: AppLock

    var body: some Scene {
        WindowGroup("Book", id: Self.windowID, for: UUID.self) { $id in
            ViewerWindow(id: id, library: library)
                .appEnvironment(store: library, settings: settings, watched: watched, lock: lock)
                .frame(minWidth: 380, minHeight: 520)
        }
        .defaultSize(width: 900, height: 760)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        // Files opened from Finder go to the library window, which asks what to do with them.
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
    }
}

/// The viewer of one window, ended when the window closes.
private struct ViewerWindow: View {
    let id: UUID?
    let library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var session: ViewerSession?

    var body: some View {
        Group {
            if let session {
                ViewerReader(session: session, library: library) {
                    // A book just added opens in the library window, which is brought forward.
                    if ViewerHub.shared.added != nil { openWindow(id: "library") }
                    dismiss()
                }
                    .navigationTitle(session.bookID.flatMap { session.store.book($0)?.title } ?? String(localized: "Book"))
            } else {
                ContentUnavailableView("No book to show", systemImage: "book.closed",
                                       description: Text("Open a book from Finder to read it here."))
            }
        }
        .onAppear { session = id.flatMap(ViewerHub.shared.session) }
        .onDisappear { session?.end() }
    }
}
#endif
