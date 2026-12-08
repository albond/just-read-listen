import Formats
import Library
// The runtime of the models on the device has no build for visionOS or Apple TV, so the app links it on iOS and the
// Mac only.
#if canImport(LocalSpeech)
import LocalSpeech
#endif
import SwiftUI

@main
struct JustReadListenApp: App {
    #if os(iOS) || os(visionOS)
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: MacAppDelegate
    #endif
    @State private var store: LibraryStore
    @State private var settings: AppSettings
    /// Kept in the library folder, so the statistics stay with the books.
    @State private var stats: ReadingStats
    @State private var lock: AppLock
    @State private var watched: WatchedFolders
    @State private var sync: SyncCenter
    /// The one owner of the sync's and the watched folders' timers, for every scene.
    @State private var activity: SyncActivity
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Formats switched off in Settings, Features are never opened, so their readers are never made.
        BookOpener.isAllowed = { Features.formatAllowed($0) }
        let store = LibraryStore(root: UITestMode.libraryRoot ?? StandMode.libraryRoot ?? LibraryStore.defaultRoot())
        // A test stand watches folders of its own, never the app's.
        let watched = StandMode.folder.map { WatchedFolders(listURL: $0.appendingPathComponent("WatchedFolders.json")) }
            ?? WatchedFolders()
        _watched = State(initialValue: watched)
        let settings = AppSettings()
        // A file opened only to view and imported later takes over its place, bookmarks and notes.
        store.viewerPlaces = ViewerPlaces.shared
        _store = State(initialValue: store)
        _settings = State(initialValue: settings)
        let stats = ReadingStats(root: store.root)
        _stats = State(initialValue: stats)
        let sync = SyncCenter(store: store, settings: settings, stats: stats)
        // The Sync button checks the watched folders too.
        sync.watched = watched
        // A file imported by hand or from a watched folder whose bytes are a book file missing here fills that book.
        store.fillMissingFile = { [weak sync] url in await sync?.fill(from: url) }
        store.filledMissingFiles = { [weak sync] ids in await sync?.filled(ids) }
        // A watched folder imports once the shelf holds what the library held at launch.
        watched.libraryReady = { [weak sync] in await sync?.waitForFirstPass() }
        _sync = State(initialValue: sync)
        _activity = State(initialValue: SyncActivity(sync: sync, watched: watched, store: store, settings: settings))
        _lock = State(initialValue: AppLock(settings: settings))
        // The page index: lines laid out are kept in Caches and books are set in the background (registered before the
        // launch ends, for the processing task).
        LineIndex.shared.configure(library: store, settings: settings)
        // The books' texts kept for the shelf's search through every book, made in the background after the page index.
        TextIndex.shared.configure(library: store)
        #if canImport(LocalSpeech)
        // The models downloaded to the device run here on first use, never allocated eagerly at launch.
        VoiceLibrary.shared.makeLocal = { LocalSynthesizer() }
        VoiceLibrary.shared.benchmark = { model, language in
            guard let local = await MainActor.run(body: { VoiceLibrary.shared.ensureLocal() }) as? LocalSynthesizer else { return 0 }
            return try await local.benchmark(model: model, language: language)
        }
        #endif
        // The watch link is made only when the feature is on (Settings, Features).
        if !UITestMode.isOn || UITestMode.storeDemo, Features.shared.isOn(.watchLink) { WatchBridge.shared.activate() }
    }

    /// The library and everything the app starts and stops with it.
    private var shelf: some View {
        ShelfView()
        #if DEBUG
            .modifier(DebugSettingsSheet())
        #endif
            .appEnvironment(store: store, settings: settings, watched: watched, stats: stats, lock: lock, sync: sync,
                            resetsOnLanguage: true)
            .task {
                // A UI test run reads its own book and talks to no other device.
                if UITestMode.isOn {
                    #if DEBUG && os(macOS)
                    UITestMode.shootWindowsIfAsked()
                    #elseif DEBUG && os(visionOS)
                    UITestMode.resizeIfAsked()
                    #endif
                    await UITestMode.seed(into: store)
                    #if DEBUG
                    ReadingStats.seedIfAsked(stats, book: store.books.first?.id)
                    #endif
                    // Store screenshots of the watch: the demo shelf talks to the watch, still with no sync.
                    if UITestMode.storeDemo { WatchBridge.shared.configure(store: store, settings: settings) }
                    return
                }
                await DemoLibrary.seedIfAsked(into: store)
                await DemoLibrary.importBooksIfAsked(into: store)
                #if DEBUG
                ReadingStats.seedIfAsked(stats, book: store.books.first?.id)
                #endif
                sync.start()
                #if os(macOS)
                // The Mac syncs while the app runs, with its window closed too.
                activity.launched()
                #endif
                // Received files an older build or an ended app left in the system's Inbox are kept with the others,
                // and discarded ones whose time is over go.
                ReceivedBox.app.adoptLeftovers(from: ReceivedFiles.systemInboxes, settled: 60)
                ReceivedBox.app.purgeDiscarded(days: ReceivedBox.discardDays)
                // Books in Recently Deleted whose time is over go (with sync off; a sync does it otherwise).
                await sync.tidyRecentlyDeleted()
                WatchBridge.shared.configure(store: store, settings: settings)
                #if os(iOS)
                ListeningPresence.shared.configure(store: store, settings: settings)
                #endif
            }
            // Leaving a scene may be the last chance to write what was counted, and to send the places read in it.
            // Leaving the app is told once, by the app-level owner (`SyncActivity`).
            .modifier(SceneLeaving {
                guard !UITestMode.isOn else { return }
                stats.saveNow()
                sync.sceneLeft()
            })
        #if os(macOS)
            // A Mac app stays active in the scene's sense while another app is in front.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                if !UITestMode.isOn { sync.resignedActive() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if !UITestMode.isOn { sync.becameActive() }
            }
            // Quitting closes no window, so the open books' clocks are stopped here, with what they still hold.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                ReadingClock.stopAll()
                stats.saveNow()
            }
        #endif
        #if os(macOS)
            .frame(minWidth: 380, minHeight: 520)
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        // One library window. A single-window scene is shown on every launch, also when the system brings back no
        // earlier windows (or only an editor), and the Dock icon brings it back after it was closed.
        Window("Library", id: "library") { shelf }
            .defaultSize(width: 1100, height: 760)
            .defaultLaunchBehavior(.presented)
            .commands {
                ReaderMenu()
                SyncMenu(sync: sync, watched: watched, store: store, settings: settings)
                RateAppCommands()
            }
        #else
        WindowGroup { shelf }
        #if !os(tvOS)
            .commands { ReaderMenu() }
        #endif
            #if os(visionOS)
            // A page of a book, upright, at arm's length; the window is resized by hand from there.
            .defaultSize(width: 860, height: 1040)
            #endif
            // Watched folders are checked and other devices' changes pulled on becoming active, then on iCloud's
            // word of a change or on a timer, once for the app however many scenes it has.
            .onChange(of: scenePhase, initial: true) { _, phase in activity.phase(phase) }
            // Now and then while the app is away: what a push did not bring, and copies whose upload finished. The
            // sync is reached directly: a launch into the background shows no scene, so nothing else has started it.
            .backgroundTask(.appRefresh(SyncCenter.refreshTaskID)) { [sync] in await sync.backgroundRefresh() }
        #endif

        #if os(macOS)
        // The book editor: a book's files, or the books being joined, put in order by hand.
        WindowGroup("Arrange Book", id: BookEditorRequest.windowID, for: BookEditorRequest.self) { $request in
            Group {
                if let request {
                    BookEditor(request: request)
                } else {
                    ContentUnavailableView("No book to arrange", systemImage: "book.closed",
                                           description: Text("Open the editor from a book on the shelf."))
                        .frame(minWidth: 760, minHeight: 480)
                }
            }
            .preferredColorScheme(settings.appLook.colorScheme)
            .appEnvironment(store: store, settings: settings, watched: watched, stats: stats, lock: lock, sync: sync)
        }
        .defaultSize(width: 980, height: 640)
        .windowResizability(.contentMinSize)
        // An editor is opened from the shelf for a book; one brought back on launch would stand in for the shelf.
        .restorationBehavior(.disabled)
        // Files opened from Finder go to the shelf; this window opens only from the shelf.
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // A file opened from another app and only viewed, not added to the library.
        ViewerScene(library: store, settings: settings, watched: watched, lock: lock)

        Settings {
            SettingsView()
                .preferredColorScheme(settings.appLook.colorScheme)
                .appEnvironment(store: store, settings: settings, watched: watched, stats: stats, lock: lock, sync: sync)
                .frame(minWidth: 640, minHeight: 440)
        }
        .defaultSize(width: 760, height: 560)
        .windowResizability(.contentMinSize)
        #endif
    }
}

#if os(iOS) || os(visionOS)
/// Tells the system which orientations are allowed right now, so the reader can lock the rotation.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        RotationLock.isSupported ? RotationLock.allowed : .all
    }

    /// CloudKit's silent push: another device saved, and the library is synced while the system allows.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await SyncCenter.current?.remoteNotification() == true ? .newData : .noData
    }
}
#endif

#if os(macOS)
/// The Mac app keeps running with its library window closed, so the library syncs and serves other devices; the
/// Dock icon brings the window back.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// CloudKit's push, where the Mac gets one: another device saved.
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        Task { @MainActor in _ = await SyncCenter.current?.remoteNotification() }
    }
}
#endif

#if DEBUG
/// `-openSettings <section>` opens Settings at that section over the shelf, for screenshots.
private struct DebugSettingsSheet: ViewModifier {
    @State private var initialSection: SettingsSection?

    func body(content: Content) -> some View {
        content
            // The section is the sheet's item, so the sheet is made with it (visionOS made it before the section was set).
            .sheet(item: $initialSection) { SettingsView(initialSection: $0) }
            .task {
                #if os(iOS) || os(visionOS)
                guard let raw = CommandLine.value(after: "-openSettings"),
                      let section = SettingsSection(rawValue: raw) else { return }
                initialSection = section
                #endif
            }
    }
}
#endif

/// Tells when this scene, not the whole app, leaves the front: an iPad keeps other scenes active meanwhile.
private struct SceneLeaving: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let left: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: phase) { _, now in
            if now != .active { left() }
        }
    }
}

/// Shared scene environment across the shelf, book editor, standalone viewer and Settings windows.
private struct AppEnvironment: ViewModifier {
    let store: LibraryStore
    let settings: AppSettings
    let watched: WatchedFolders
    let stats: ReadingStats?
    let lock: AppLock
    let sync: SyncCenter?
    /// Only the shelf is made again for a new language pack. A viewer window would end its session (and lose
    /// its files), and an editor or Settings window would lose what is open in it.
    let resetsOnLanguage: Bool

    func body(content: Content) -> some View {
        content
            .id(resetsOnLanguage ? LanguagePacks.shared.revision : 0)
            .environment(store)
            .environment(settings)
            .environment(watched)
            .environment(stats)
            .environment(lock)
            .environment(sync)
            .tint(settings.accent.tint)
            .underLock(lock)
    }
}

extension View {
    func appEnvironment(
        store: LibraryStore,
        settings: AppSettings,
        watched: WatchedFolders,
        stats: ReadingStats? = nil,
        lock: AppLock,
        sync: SyncCenter? = nil,
        resetsOnLanguage: Bool = false
    ) -> some View {
        modifier(AppEnvironment(store: store, settings: settings, watched: watched, stats: stats, lock: lock, sync: sync,
                                resetsOnLanguage: resetsOnLanguage))
    }
}
