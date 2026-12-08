import Combine
import os
import SwiftUI
import WatchKit
import WatchLink

@main
struct JustReadWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var delegate
    @State private var session = WatchSession.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Started here and not in a view: a launch in the background for a complication update has no view.
        WatchSession.shared.start()
        #if DEBUG
        if let demo = DebugCommands.demoState { WatchSession.shared.showDemo(demo) }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RemoteView()
                .environment(session)
                .task {
                    #if DEBUG
                    await DebugCommands.runIfAsked(session)
                    #endif
                }
        }
        // A play or pause given in Control Centre brings the app forward to send it.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.sendPending() }
        }
        .backgroundTask(.watchConnectivity) {
            await WatchSession.shared.waitForContent()
        }
    }
}

/// The system's calls to the app. While iPhone plays a book, the system may bring the app forward on its own (the
/// companion's audio app starts by itself on the watch, as Now Playing would): the player comes to the front then.
/// Each launch, activation and Now Playing call goes to the unified log, category "launch"; the Now Playing call
/// says what state the app was in when it came. Nothing is written to the watch's storage.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    static let showPlayer = Notification.Name("WatchAppDelegate.showPlayer")
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "JustReadListenWatch", category: "launch")

    func applicationDidFinishLaunching() {
        Self.log.info("launch at \(Date.now.ISO8601Format(), privacy: .public)")
    }

    func applicationDidBecomeActive() {
        Self.log.info("active at \(Date.now.ISO8601Format(), privacy: .public)")
    }

    func handleRemoteNowPlayingActivity() {
        Self.log.info("remote now playing at \(Date.now.ISO8601Format(), privacy: .public), app \(Self.name(of: WKApplication.shared().applicationState), privacy: .public)")
        NotificationCenter.default.post(name: Self.showPlayer, object: nil)
    }

    private static func name(of state: WKApplicationState) -> String {
        switch state {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }
}

/// A page pushed over the player, each with a back button at the top: the chapter list, the books read lately
/// (from the controls a pull down reveals, and from the chapter list's top bar), iPhone's volume alone and the
/// reading speed alone.
enum WatchPage: Hashable {
    case chapters, books, volume, speed
}

/// The player, with nothing to scroll to but the controls the system reveals above it: the crown is the volume's
/// and nothing else's while it is on screen. The books read lately and the chapter list open over it from those
/// controls, the books also from the chapter list, and the volume from its control in the corner. Before anything is
/// open on the phone, the books read lately and a hint. The time is looked at every few seconds, so a state the
/// phone stopped confirming, and a guess it never confirmed, change on their own.
struct RemoteView: View {
    @Environment(WatchSession.self) private var session
    @State private var path = DebugCommands.openPages
    @State private var opened = Date.now
    /// The pages grow out of the player's controls that open them.
    @Namespace private var pages

    var body: some View {
        // Share the freshness clock with the badge and tick on its minute boundaries.
        let start = session.reading()?.sleepEnds.map { SleepCountdown.minuteBeat(until: $0) } ?? opened
        TimelineView(.periodic(from: start, by: 5)) { context in
            content(at: context.date)
        }
    }

    private func content(at now: Date) -> some View {
        let reading = session.reading(at: now)
        let palette = WatchPalette(look: session.look, reading: reading)
        return NavigationStack(path: $path) {
            if let reading {
                NowPlayingView(reading: reading, sleepBadge: SleepBadge.of(reading, now: now),
                               freshness: session.freshness(at: now), palette: palette, active: path.isEmpty, pages: pages) { path.append($0) }
                    .navigationDestination(for: WatchPage.self) { page in
                        Group {
                            switch page {
                            case .chapters:
                                ChapterView(reading: reading, palette: palette, showBooks: { path.append(.books) }) { path = [] }
                            case .books:
                                RecentBooksView(palette: palette, current: reading.bookID) { path = [] }
                            case .volume:
                                VolumeView(level: reading.volume, phoneLevel: session.state?.reading?.volume, palette: palette)
                            case .speed:
                                SpeedView(speed: reading.speed, phoneSpeed: session.state?.reading?.speed, palette: palette)
                            }
                        }
                        // Out of the player's control; the books opened from the chapter list come the usual way.
                        .zoomedPage(page, in: page == .books && path.first != .books ? nil : pages)
                    }
            } else {
                EmptyStateView(palette: palette)
            }
        }
        .foregroundStyle(palette.foreground)
        .tint(palette.key)
        // The system brought the app forward for what iPhone plays: the player, not a page left open over it.
        .onReceive(NotificationCenter.default.publisher(for: WatchAppDelegate.showPlayer)) { _ in path = [] }
    }
}

/// Debug-build launch arguments for exercising the remote: `-remoteCommand <command>` sends one command after launch,
/// `-page chapter|books|volume|speed` opens a panel, `-demoReading off|<minutes>m|<chapters>ch` shows a demo
/// reading (`-demoLook light` for the light face).
enum DebugCommands {
    static var demoState: RemoteState? {
        #if DEBUG
        guard let timer = CommandLine.value(after: "-demoReading") else { return nil }
        let now = Date.now
        var reading = NowReading(bookID: UUID(), title: "The Adventures of Sherlock Holmes", author: "Arthur Conan Doyle",
                                 chapterTitle: "The Red-Headed League", chapter: 1, chapterCount: 12, progress: 0.18,
                                 keyDark: RGB(red: 0.95, green: 0.72, blue: 0.35), keyLight: RGB(red: 0.62, green: 0.38, blue: 0.08),
                                 speaking: true, speed: 1.25, volume: 0.6)
        if timer.hasSuffix("ch"), let chapters = Int(timer.dropLast(2)) {
            reading.sleepTimer = .chapters(chapters)
            reading.sleepChaptersLeft = chapters
        } else if timer.hasSuffix("m"), let minutes = Int(timer.dropLast()) {
            reading.sleepTimer = .minutes(minutes)
            // A second short: the count, rounded up, shows the minutes asked for.
            reading.sleepEnds = now.addingTimeInterval(Double(minutes) * 60 - 1)
        }
        let look: WatchLook = CommandLine.value(after: "-demoLook") == "light" ? .light : .dark
        // Sent "in the future", so the made-up phone never goes quiet while the screenshots are taken.
        return RemoteState(reading: reading, look: look, sentAt: now.addingTimeInterval(3600))
        #else
        nil
        #endif
    }

    static var openPages: [WatchPage] {
        #if DEBUG
        switch CommandLine.value(after: "-page") {
        case "chapter": [.chapters]
        case "books": [.chapters, .books]
        case "volume": [.volume]
        case "speed": [.speed]
        default: []
        }
        #else
        []
        #endif
    }

    #if DEBUG
    static func runIfAsked(_ session: WatchSession) async {
        guard let name = CommandLine.value(after: "-remoteCommand") else { return }
        try? await Task.sleep(for: .seconds(4))
        let speed = session.reading()?.speed ?? 1
        let command: RemoteCommand? = switch name {
        case "play": .togglePlay
        case "next": .sentence(1)
        case "previous": .sentence(-1)
        case "nextChapter": .chapter(1)
        case "previousChapter": .chapter(-1)
        case "faster": .speed(Speed.stepped(speed, by: 4))
        case "slower": .speed(Speed.stepped(speed, by: -4))
        case "sleepChapter": .sleep(.chapter)
        case "sleep15": .sleep(.quarter)
        case "sleep60": .sleepTimer(for: .minutes(60))
        case "sleep10Chapters": .sleepTimer(for: .chapters(10))
        case "chapter1": .goToChapter(0)
        default: nil
        }
        if let command { session.send(command) }
    }
    #endif
}

#if DEBUG
nonisolated extension CommandLine {
    static func value(after flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
#endif
