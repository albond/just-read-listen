#if os(macOS)
import Library
import SwiftUI

/// The menu bar's Sync menu on the Mac: "Sync" (⌘R), the Sync button's run, which syncs and checks the watched
/// folders at once, with how the last run and sync went.
struct SyncMenu: Commands {
    let sync: SyncCenter
    let watched: WatchedFolders
    let store: LibraryStore
    let settings: AppSettings

    var body: some Commands {
        CommandMenu("Sync") {
            SyncMenuItems(sync: sync, watched: watched, store: store, settings: settings)
        }
    }
}

/// The items, as a view, so they follow the sync and the folder list as these change.
private struct SyncMenuItems: View {
    let sync: SyncCenter
    let watched: WatchedFolders
    let store: LibraryStore
    let settings: AppSettings

    var body: some View {
        if sync.offersButton(folders: !watched.folders.isEmpty) {
            // A press while a run goes on joins it.
            Button("Sync") { Task { await sync.runButton() } }
                .keyboardShortcut("r", modifiers: .command)
        }
        if let line = SyncStatusPanel.resultLine(sync.lastResult) {
            Button(line) {}
                .disabled(true)
        }
        if sync.isOn {
            // The status Settings shows, as a line that can't be chosen.
            Button(sync.status()) {}
                .disabled(true)
            Button("Cover Signs") { sync.showsCoverSigns = true }
        } else if !SyncCenter.disabledLocally {
            Button("Sync is off") {}
                .disabled(true)
        }
    }
}
#endif
