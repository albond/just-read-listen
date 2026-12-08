#if !os(tvOS)
import LocalAuthentication
#endif
import SwiftUI
#if os(iOS) || os(visionOS) || os(tvOS)
import UIKit
#else
import AppKit
#endif

/// Keeps the app closed until its owner proves who they are, and hides the library from the app switcher.
/// The cover sits above every window, sheets included, so nothing under it can be seen, touched or read out.
/// Reading aloud goes on under it.
@Observable
final class AppLock {
    static weak var shared: AppLock?
    static var isLocked: Bool { shared?.locked == true }

    private(set) var locked: Bool
    /// A plain cover while the app is not in front, so the app switcher's picture shows no books.
    private(set) var obscured = false
    /// Why the last unlock did not work, for the lock screen.
    private(set) var problem: String?
    private(set) var authenticating = false

    @ObservationIgnored private let settings: AppSettings
    /// When the app went to the background (iOS) or lost the focus (Mac).
    @ObservationIgnored private var awaySince: Date?
    @ObservationIgnored private var pendingLock: Task<Void, Never>?
    /// The automatic unlock is asked for once each time the app locks.
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    #if os(iOS) || os(visionOS) || os(tvOS)
    @ObservationIgnored private var covers: [ObjectIdentifier: UIWindow] = [:]
    /// The window that had the keys in each scene before its cover took them.
    @ObservationIgnored private var keyBeforeLock: [ObjectIdentifier: WeakWindow] = [:]
    /// The app's own windows hidden from VoiceOver while locked.
    @ObservationIgnored private var hiddenFromVoiceOver: [WeakWindow] = []
    #else
    @ObservationIgnored private var covers: [ObjectIdentifier: MacCover] = [:]
    @ObservationIgnored private var keyMonitor: Any?
    #endif

    init(settings: AppSettings) {
        self.settings = settings
        locked = settings.lockEnabled
        Self.shared = self
        listen()
        if locked { notifyLockChanged() }
    }

    /// The symbol of the way this device unlocks.
    var symbol: String {
        #if os(tvOS)
        "lock.open"
        #else
        switch DeviceOwner.biometry {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        default: "lock.open"
        }
        #endif
    }

    // MARK: Coming and going

    private func listen() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ action: @escaping @MainActor (AppLock) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
        #if os(iOS) || os(visionOS) || os(tvOS)
        on(UIApplication.willResignActiveNotification) { $0.resignedActive() }
        on(UIApplication.didEnterBackgroundNotification) { $0.wentAway() }
        // Before the app is seen again, so its content never flashes up.
        on(UIApplication.willEnterForegroundNotification) { $0.cameBack() }
        on(UIScene.willEnterForegroundNotification) { $0.refreshCovers() }
        on(UIApplication.didBecomeActiveNotification) { $0.becameActive() }
        #else
        on(NSApplication.didResignActiveNotification) { $0.wentAway() }
        on(NSApplication.didBecomeActiveNotification) {
            $0.cameBack()
            $0.becameActive()
        }
        // Windows opened while locked are covered too.
        on(NSApplication.didUpdateNotification) { if $0.locked { $0.refreshCovers() } }
        on(NSApplication.willUnhideNotification) { if $0.locked { $0.refreshCovers() } }
        #endif
    }

    private func resignedActive() {
        guard settings.lockEnabled, settings.hideInSwitcher, !authenticating else { return }
        obscured = true
        refreshCovers()
    }

    private func wentAway() {
        // The unlock prompt itself takes the focus away; that is not leaving the app.
        guard settings.lockEnabled, !authenticating else { return }
        // Leaving while still locked: the next return asks again, even if the last prompt was cancelled.
        if locked {
            asked = false
            return
        }
        awaySince = .now
        pendingLock?.cancel()
        if settings.lockAfter == 0 {
            lock()
        } else {
            // Locks while away once the time is up, if the app still runs then.
            let delay = settings.lockAfter
            pendingLock = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.awaySince != nil else { return }
                self.lock()
            }
        }
    }

    private func cameBack() {
        pendingLock?.cancel()
        pendingLock = nil
        if settings.lockEnabled, let since = awaySince, Date.now.timeIntervalSince(since) >= Double(settings.lockAfter) { lock() }
        awaySince = nil
    }

    private func becameActive() {
        #if !os(tvOS)
        DeviceOwner.refreshBiometry()
        #endif
        if obscured { obscured = false }
        refreshCovers()
        guard locked, !asked else { return }
        asked = true
        #if DEBUG
        // For screenshots of the lock screen: no automatic prompt.
        if ProcessInfo.processInfo.arguments.contains("-holdLock") { return }
        #endif
        Task { await unlock() }
    }

    private func lock() {
        guard settings.lockEnabled, !locked else { return }
        locked = true
        asked = false
        problem = nil
        refreshCovers()
        notifyLockChanged()
    }

    // MARK: Unlocking

    func unlock() async {
        guard locked, !authenticating else { return }
        problem = nil
        #if os(tvOS)
        // Apple TV has no lock (its settings are not offered there), so there is nothing to prove.
        open()
        #else
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // With no passcode or password left there is nothing to prove; keeping the owner out helps nobody.
            if let error, error.code == LAError.passcodeNotSet.rawValue {
                open()
            } else {
                problem = DeviceOwner.reason(for: error)
            }
            return
        }
        authenticating = true
        defer { authenticating = false }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Unlock your library"))
            open()
        } catch let failure as LAError where [.userCancel, .systemCancel, .appCancel].contains(failure.code) {
            // Cancelled: the lock screen stays, with its button.
        } catch let failure as LAError where failure.code == .authenticationFailed {
            problem = String(localized: "That didn't match. Try again.")
        } catch {
            problem = error.localizedDescription
        }
        #endif
    }

    private func open() {
        locked = false
        problem = nil
        awaySince = nil
        refreshCovers()
        notifyLockChanged()
    }

    private func notifyLockChanged() {
        MediaKeys.shared.lockChanged(locked: locked)
        WatchBridge.shared.lockChanged()
    }

    // MARK: Covers

    private var coverShown: Bool { locked || obscured }

    #if os(iOS) || os(visionOS) || os(tvOS)
    /// A window above all others in every scene, sheets and alerts included.
    private func refreshCovers() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let live = Set(scenes.map(ObjectIdentifier.init))
        for key in covers.keys where !live.contains(key) {
            covers[key] = nil
            keyBeforeLock[key] = nil
        }
        for scene in scenes {
            let key = ObjectIdentifier(scene)
            if coverShown {
                let window = covers[key] ?? makeCover(in: scene)
                covers[key] = window
                window.overrideUserInterfaceStyle = settings.appLook.colorScheme.map { $0 == .dark ? .dark : .light } ?? .unspecified
                if locked, window.isHidden || !window.isKeyWindow {
                    // The window that had the keys gets them back when the lock opens, whether the cover was
                    // already up for the app switcher or not.
                    if keyBeforeLock[key]?.window == nil, let current = scene.keyWindow, current !== window {
                        keyBeforeLock[key] = WeakWindow(current)
                    }
                    window.makeKeyAndVisible()
                } else if window.isHidden {
                    window.isHidden = false
                }
            } else {
                if let window = covers[key], !window.isHidden { window.isHidden = true }
                if let previous = keyBeforeLock.removeValue(forKey: key)?.window { previous.makeKey() }
            }
            // VoiceOver reads nothing from the app's own windows while locked, sheets and alerts included.
            if locked {
                for other in scene.windows where other !== covers[key] && !other.accessibilityElementsHidden {
                    other.accessibilityElementsHidden = true
                    hiddenFromVoiceOver.append(WeakWindow(other))
                }
            }
        }
        if !locked, !hiddenFromVoiceOver.isEmpty {
            for entry in hiddenFromVoiceOver { entry.window?.accessibilityElementsHidden = false }
            hiddenFromVoiceOver = []
        }
    }

    private func makeCover(in scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: LockScreen(lock: self, settings: settings))
        // VoiceOver reads only the lock screen, nothing in the windows under it.
        host.view.accessibilityViewIsModal = true
        window.rootViewController = host
        window.isHidden = true
        return window
    }
    #else
    /// On the Mac the lock screen fills the content of every window and sheet; the toolbar is hidden with it, and
    /// the window's title, which the Window menu, the Dock and Mission Control show, is blanked. Minimized windows
    /// and those of a hidden app are covered too, so their pictures in the Dock show no page.
    private func refreshCovers() {
        let windows = NSApp.windows
        for (key, cover) in covers where !coverShown || !windows.contains(where: { $0 === cover.window }) {
            cover.view.removeFromSuperview()
            let window = cover.window
            if cover.toolbar { window.toolbar?.isVisible = true }
            window.title = cover.title
            window.subtitle = cover.subtitle
            window.isExcludedFromWindowsMenu = cover.excludedFromMenu
            // The keys go back where they were, so arrows and Space turn the page again without a click.
            if window.firstResponder == nil || window.firstResponder === window,
               let previous = cover.responder, previous.window === window {
                window.makeFirstResponder(previous)
            }
            covers[key] = nil
        }
        if coverShown {
            for window in windows {
                guard let content = window.contentView,
                      window.styleMask.contains(.titled) || window.sheetParent != nil else { continue }
                if let cover = covers[ObjectIdentifier(window)] {
                    // SwiftUI may write a new title meanwhile; it is kept for later and blanked again.
                    if !window.title.isEmpty { cover.title = window.title }
                    if !window.subtitle.isEmpty { cover.subtitle = window.subtitle }
                    blankTitle(of: window)
                    continue
                }
                let view = NSHostingView(rootView: LockScreen(lock: self, settings: settings))
                view.frame = content.bounds
                view.autoresizingMask = [.width, .height]
                content.addSubview(view, positioned: .above, relativeTo: nil)
                let toolbar = window.toolbar?.isVisible == true
                if toolbar { window.toolbar?.isVisible = false }
                let cover = MacCover(window: window, view: view, toolbar: toolbar)
                if let responder = window.firstResponder as? NSView, responder.window === window { cover.responder = responder }
                blankTitle(of: window)
                window.makeFirstResponder(view)
                covers[ObjectIdentifier(window)] = cover
            }
        }
        // Keys typed while locked go nowhere, except Return, which unlocks, and the app's and windows' own
        // commands: quit, hide, minimize, close and cycle through the windows.
        if coverShown, keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let returnKey = event.keyCode == 36 || event.keyCode == 76
                let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
                    && Self.passingCommands.contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
                let swallow = MainActor.assumeIsolated {
                    guard let self, self.locked, !command else { return false }
                    if returnKey { Task { await self.unlock() } }
                    return true
                }
                return swallow ? nil : event
            }
        } else if !coverShown, let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// Command-key shortcuts that work under the lock: none of them shows anything of the library.
    private nonisolated static let passingCommands: Set<String> = ["q", "h", "m", "w", "`", "~"]

    private func blankTitle(of window: NSWindow) {
        if !window.title.isEmpty { window.title = "" }
        if !window.subtitle.isEmpty { window.subtitle = "" }
        if !window.isExcludedFromWindowsMenu { window.isExcludedFromWindowsMenu = true }
    }
    #endif
}

#if os(iOS) || os(visionOS) || os(tvOS)
/// A window held without keeping it alive.
private struct WeakWindow {
    weak var window: UIWindow?
    init(_ window: UIWindow) { self.window = window }
}
#else
/// The lock screen over one Mac window, and what it put aside there.
private final class MacCover {
    let window: NSWindow
    let view: NSView
    /// Whether the toolbar was showing.
    let toolbar: Bool
    let excludedFromMenu: Bool
    var title: String
    var subtitle: String
    /// The view that had the keys before the cover took them.
    weak var responder: NSView?

    init(window: NSWindow, view: NSView, toolbar: Bool) {
        self.window = window
        self.view = view
        self.toolbar = toolbar
        excludedFromMenu = window.isExcludedFromWindowsMenu
        title = window.title
        subtitle = window.subtitle
    }
}
#endif

/// The opaque screen over the app while it is locked; a plain one while it is only hidden from the app switcher.
struct LockScreen: View {
    let lock: AppLock
    let settings: AppSettings
    /// The icon grows with the app's name under it.
    @ScaledMetric(relativeTo: .title2) private var iconSide = 80

    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            if lock.locked {
                VStack(spacing: 20) {
                    AppIconImage(side: iconSide)
                        .accessibilityHidden(true)
                    VStack(spacing: 4) {
                        Text("Just Read & Listen")
                            .font(.title2.weight(.semibold))
                        Text("Locked")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await lock.unlock() }
                    } label: {
                        Label("Unlock", systemImage: lock.symbol)
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(lock.authenticating)
                    if let problem = lock.problem {
                        Text(problem)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(32)
            }
        }
        .tint(settings.accent.tint)
        .preferredColorScheme(settings.appLook.colorScheme)
    }
}

/// The app's icon, or a stand-in where the system does not hand it out.
private struct AppIconImage: View {
    let side: CGFloat

    var body: some View {
        Group {
            #if os(macOS)
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .scaledToFit()
            #else
            if let icon = Self.icon {
                // The corners of a home screen icon: a share of its side.
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous))
            } else {
                Image(systemName: "books.vertical.fill")
                    .resizable()
                    .scaledToFit()
                    .padding(side * 0.175)
                    .foregroundStyle(.tint)
            }
            #endif
        }
        .frame(width: side, height: side)
    }

    #if os(iOS) || os(visionOS) || os(tvOS)
    private static let icon: UIImage? = {
        let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let name = (primary?["CFBundleIconFiles"] as? [String])?.last ?? primary?["CFBundleIconName"] as? String
        return name.flatMap(UIImage.init(named:))
    }()
    #endif
}

/// Hides a sheet's or popover's content from VoiceOver while locked; they are windows of their own on the Mac,
/// out of reach of the window under them.
private struct HiddenUnderLock: ViewModifier {
    @Environment(AppLock.self) private var lock: AppLock?

    func body(content: Content) -> some View {
        content.accessibilityHidden(lock?.locked ?? false)
    }
}

extension View {
    /// Content presented over a window (a sheet, a popover), hidden from VoiceOver under the lock.
    func hiddenUnderLock() -> some View {
        modifier(HiddenUnderLock())
    }

    /// A window's content under the lock: hidden from VoiceOver and covered from the first frame, before the
    /// lock's own cover is in place.
    func underLock(_ lock: AppLock) -> some View {
        accessibilityHidden(lock.locked)
            .overlay {
                if lock.locked || lock.obscured {
                    Rectangle().fill(.background).ignoresSafeArea()
                }
            }
    }
}
