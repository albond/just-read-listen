import Library
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The one owner of the sync's timers for the whole app: the poll of other devices'
/// changes and the check of watched folders run once, however many scenes the app has. On iPhone and iPad they run
/// while any scene is active (the app-level scene phase); on the Mac while the app runs, its library window open or
/// not. A Mac with no window on screen polls every minute and holds an activity against App Nap meanwhile, which never
/// keeps the Mac awake.
@MainActor
final class SyncActivity {
    private let sync: SyncCenter
    private let watched: WatchedFolders
    private let store: LibraryStore
    private let settings: AppSettings
    private var presence: SyncPresence
    private var syncLoop: Task<Void, Never>?
    private var folderLoop: Task<Void, Never>?
    #if os(macOS)
    private var nap: (any NSObjectProtocol)?
    private var windowObservers: [any NSObjectProtocol] = []
    #endif

    init(sync: SyncCenter, watched: WatchedFolders, store: LibraryStore, settings: AppSettings) {
        self.sync = sync
        self.watched = watched
        self.store = store
        self.settings = settings
        #if os(macOS)
        presence = SyncPresence(platform: .mac)
        #else
        presence = SyncPresence(platform: .touch)
        #endif
    }

    /// A UI test run and a copy that never syncs keep no timers of their own.
    private var enabled: Bool { !UITestMode.isOn }

    #if os(macOS)
    /// The Mac app started: the timers run from now until it quits, and follow whether a window is on screen.
    func launched() {
        guard enabled, !presence.appActive else { return }
        presence.appActive = true
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                                          NSWindow.didBecomeMainNotification, NSWindow.didMiniaturizeNotification,
                                          NSWindow.didDeminiaturizeNotification, NSApplication.didHideNotification,
                                          NSApplication.didUnhideNotification]
        for name in names {
            windowObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // A closing window is still listed while its notification runs: look a moment later.
                Task { @MainActor in
                    await Task.yield()
                    self?.windowsChanged()
                }
            })
        }
        windowsChanged()
        followSyncSwitch()
    }

    /// Sync turned on or off while no window is on screen: the activity against App Nap follows.
    private func followSyncSwitch() {
        withObservationTracking { _ = sync.isOn } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.followSyncSwitch()
            }
        }
    }

    /// Whether any window of the app is on screen: shown, not in the Dock, and not covered entirely.
    private func windowsChanged() {
        let onScreen = !NSApp.isHidden && NSApp.windows.contains { window in
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) && window.canBecomeMain
        }
        guard onScreen != presence.onScreen || syncLoop == nil else { return }
        presence.onScreen = onScreen
        update()
    }
    #else
    /// The app-level scene phase: active while any scene is.
    func phase(_ phase: ScenePhase) {
        guard enabled else { return }
        let active = phase == .active
        guard active != presence.appActive else { return }
        presence.appActive = active
        update()
        if !active {
            sync.leaving()
            sync.scheduleBackgroundRefresh()
        }
    }
    #endif

    private func update() {
        sync.presence = presence.presence
        if presence.runsTimers {
            if syncLoop == nil {
                let sync = sync
                syncLoop = Task { await sync.keepSyncing() }
            }
            if folderLoop == nil {
                let watched = watched, store = store, settings = settings
                folderLoop = Task { await watched.keepChecking(into: store) { settings.grouping } }
            }
        } else {
            syncLoop?.cancel()
            syncLoop = nil
            folderLoop?.cancel()
            folderLoop = nil
        }
        #if os(macOS)
        let holds = presence.holdsNapActivity(syncOn: sync.isOn)
        if holds, nap == nil {
            nap = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                        reason: "Syncing the library with no window open")
        } else if !holds, let nap {
            ProcessInfo.processInfo.endActivity(nap)
            self.nap = nil
        }
        #endif
    }
}
