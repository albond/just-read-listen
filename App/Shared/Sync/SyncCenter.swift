import Foundation
import FolderImport
import Library
import Network
import Observation
import os
import ReaderCore
#if os(iOS) || os(visionOS) || os(tvOS)
import BackgroundTasks
import UIKit
#elseif os(macOS)
import AppKit
import IOKit
#endif

/// Keeps the library in step with the sync folder: picks the backends from the settings, decides when to sync,
/// and fetches a book's files when it is opened. Only one sync runs at a time.
@MainActor
@Observable
final class SyncCenter {
    let engine: SyncEngine
    /// Books with a file that is only in the sync folder for now.
    private(set) var notDownloaded: Set<Book.ID> = []
    /// The store that keeps the book files for good is one the user cannot empty by browsing (CloudKit, a server):
    /// only then does this device let its own copies go (BrowseSafe). As of the last sync.
    private(set) var freesSpaceSafely = false
    /// What "Free space for books not opened in" would let go now, for the chosen days; nil while
    /// nothing can be freed here.
    private(set) var freeable: FilePlan.Item?
    /// Files of Reading and To read books coming down ahead on Wi-Fi.
    private(set) var prefetching = false
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// A sync is running now.
    private(set) var syncing = false
    /// Downloads running, by book: from where, how many bytes, how far.
    private(set) var downloads: [Book.ID: FileDownload] = [:]
    /// Where the files of books are (stores, other devices), as last looked up; forgotten at each sync.
    @ObservationIgnored private(set) var whereabouts: [Book.ID: BookWhereabouts] = [:]
    /// The other devices of the library, newest first, as of the last sync.
    private(set) var peers: [SyncPeer] = []
    /// Counts the syncs that finished, for views that show what they asked the engine.
    private(set) var syncCount = 0
    /// The choice after switching devices: the other devices' newer real places of the book open here (or of the
    /// book read here last), the book another device read last, a voice reading elsewhere. Nil when there is
    /// nothing to choose. Looked for when the app becomes active and when a book opens.
    private(set) var choice: ContinueChoice?
    /// The choice as it is offered now. Over the shelf only rows of books in Reading (`ContinueOffer`), besides the
    /// next book of a series and a live "Listen here" (`ContinueChoice.offered`): a book moved to another status, here
    /// or on another device, is not offered, and the card follows a status change at once. An open book is asked
    /// about whatever its status.
    var offeredChoice: ContinueChoice? {
        guard let choice, openBooks.isEmpty else { return choice }
        return choice.offered { store.book($0) }
    }
    /// Books whose voice started here and whose place has not gone out since: the next saved place goes at once,
    /// so the other devices can offer "Listen here".
    @ObservationIgnored private var voiceToAnnounce: Set<Book.ID> = []
    /// A book whose files were asked for from another device, arrived while the reader waited for it: the shelf
    /// opens it.
    var arrived: Book.ID?
    /// A book continued from another device by Handoff, with the place to open it at: the shelf opens it.
    var continuation: Continuation?
    /// The shelf shows what the signs on the covers mean (asked for from "More", or from the Sync menu on the Mac).
    var showsCoverSigns = false
    /// A problem with the setup itself (no folder chosen, no address), in plain words.
    private(set) var setupProblem: String?
    /// An SMB share or a WebDAV server picked for the library in Settings that isn't filled in or reachable yet.
    /// Until it is, the library keeps syncing where it did (`librarySync` stays as it was); then it moves there.
    private(set) var pendingLibrary: LibrarySync?
    /// The books open in a reader, with how many readers show each (one per window); their files are never removed.
    private(set) var openBooks: [Book.ID: Int] = [:]
    /// Open books the reader moved in by a jump since they were opened: their Handoff carries the jump.
    @ObservationIgnored private var jumpedWhileOpen: Set<Book.ID> = []
    /// True when the SMB share holding the sync folder is not mounted.
    private(set) var serverNotConnected = false
    /// True while connecting to the SMB server.
    private(set) var connecting = false
    /// Whether the app's own iCloud folder can be used here.
    private(set) var iCloud: ICloudState = .unknown
    /// A problem with the server that keeps the book files apart from the library, in plain words.
    private(set) var filesProblem: String?
    /// How the CloudKit channel beside the iCloud folder is doing; nil where it is not used.
    private(set) var cloudKit: CloudKitStatus?

    static let passwordAccount = "sync.webDAV.password"
    /// Where the sync keeps this device's own marks: the app's settings, or a test stand's.
    private static var defaults: UserDefaults { StandMode.defaults ?? .standard }

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let stats: ReadingStats
    /// Whether the network is neither constrained (Low Data Mode) nor expensive (cellular, a hotspot): covers missing
    /// from a store are only put there in bulk then.
    @ObservationIgnored private var networkIsCheap = true
    /// Whether the network is in Low Data Mode: only the covers on screen come down then.
    @ObservationIgnored private var networkIsConstrained = false
    /// A sync asked for because a cover came on screen in Low Data Mode, a moment after the scrolling settles.
    @ObservationIgnored private var coverPass: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "JustReadListen", category: "sync")
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let support: URL
    /// The folder chosen for the library instead of the app's own iCloud folder, while it is open.
    @ObservationIgnored private var picked: OpenFolder?
    /// The folder on the SMB share, while it is open, for the library or for the book files.
    @ObservationIgnored private var share: OpenFolder?
    /// The app's own iCloud folder, once found.
    @ObservationIgnored private var container: URL?
    /// The iCloud account changed while the library syncs through iCloud: sync pauses
    /// until the reader chooses on `AccountChangeCard`. Nothing is merged silently.
    struct AccountChange: Identifiable, Equatable {
        let id = UUID()
        /// The key of the account signed in before (`SyncEngine.accountKey`); empty when its state is kept already.
        let old: String
        let new: String
        let identity: Data
    }

    /// The question about the account, on screen until it is answered.
    var accountChange: AccountChange?
    #if DEBUG
    /// The account the test question names ("-uiTestAccountChangeAfter").
    static let testAccount = "ui-test-account"
    #endif
    /// The answer was "Keep separate" for the account signed in now: sync stays paused while it is.
    private var keptSeparate: String? {
        get { Self.defaults.string(forKey: "sync.accountSeparate") }
        set { Self.defaults.set(newValue, forKey: "sync.accountSeparate") }
    }

    /// Sync waits for the answer about the account, or this account is kept separate.
    var accountPaused: Bool {
        guard debugRoot == nil, settings.librarySync == .iCloud else { return false }
        return accountChange != nil || keptSeparate != nil
    }
    @ObservationIgnored private var identityObserver: (any NSObjectProtocol)?
    /// A sync already tried to connect to the SMB server since the share was last found; it is not tried again.
    @ObservationIgnored private var triedConnecting = false
    @ObservationIgnored private var debugRoot: URL?
    /// With `debugRoot`: a folder that stands in for a server keeping the book files, or none for only on the devices.
    @ObservationIgnored private var debugFiles: URL?
    @ObservationIgnored private var debugFilesOnDevices = false
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var firstChange: Date?
    /// When the first explicit single action among the changes waiting was made, if one was.
    @ObservationIgnored private var firstExplicit: Date?
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var filesKey = 0
    @ObservationIgnored private var filesGeneration = 0
    @ObservationIgnored private var refreshMissingTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// True from the start of a sync until its own changes to the shelf have been seen.
    @ObservationIgnored private var inSync = false
    /// A change to the shelf or the synced settings was seen while a sync ran; it may be the user's.
    @ObservationIgnored private var changedInSync = false
    /// One of the changes seen while a sync ran was an explicit single action, sent sooner once the sync ends.
    @ObservationIgnored private var explicitInSync = false
    /// The synced settings as a sync left them after taking another device's, to tell them from the user's.
    @ObservationIgnored private var settingsAfterApply: SyncedSettings?
    /// The synced settings the reader changed here and the sync has not sent yet (`SyncOptions.settingChanges`).
    @ObservationIgnored private var settingChanges = SettingChangeLog(
        paths: Set(SyncCenter.defaults.stringArray(forKey: SyncCenter.settingChangesKey) ?? []),
        workedOut: SyncCenter.workedOutSettings)
    /// The reader's changes handed to the running sync, and those noted since it last read the settings.
    @ObservationIgnored private var settingChangesHanded: Set<String> = []
    @ObservationIgnored private var settingChangesSinceRead: Set<String> = []
    /// The groups of settings synced here when the settings were last looked at (`syncedGroups`), kept across launches
    /// under a key 202612050225 never writes: a group switched on under that build is told at the next launch.
    @ObservationIgnored private var settingGroupsSeen: Set<String> = [] {
        didSet { if settingGroupsSeen != oldValue { Self.defaults.set(settingGroupsSeen.sorted(), forKey: Self.settingGroupsSeenKey) } }
    }
    @ObservationIgnored private var settingChangeNote: Task<Void, Never>?
    /// When books were last downloaded by hand or on opening; the files of such a book are kept like a read one's.
    @ObservationIgnored private var downloadedAt: [Book.ID: Date]
    /// Watches the heads in the app's iCloud folder, so another device's edit is pulled within a second or two.
    @ObservationIgnored private var watch: UbiquitousChangeWatch?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var pushPending: Task<Void, Never>?
    /// The app is in front.
    @ObservationIgnored private var active = false
    /// The cadence of looks for other devices' changes and of retries; its numbers are settings.
    @ObservationIgnored private let cadence = SyncCadence.standard
    /// Whether the store can be reached; while it cannot, the sync waits calmly ("Offline · will sync when connected").
    private(set) var reach = SyncReachability()
    /// Where the app is, set by its one owner of the timers (`SyncActivity`).
    @ObservationIgnored var presence: SyncCadence.Presence = .foreground {
        didSet { if presence != oldValue { pokePoll() } }
    }
    /// When a change was last seen or sent, or the app came to the front: a polled store is looked at often then.
    @ObservationIgnored private var lastStir: Date?
    @ObservationIgnored private var lastPoll: Date?
    @ObservationIgnored private var pollSleeper: Task<Void, Never>?
    /// The try that waits for the end of a backoff, or for the network that came back.
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// The last pass found the store out of reach (an expected absence).
    @ObservationIgnored private var lastPassAbsent = false
    /// Launch's setup (iCloud, CloudKit, the key-value store), awaited by a background refresh of a cold launch.
    @ObservationIgnored private var setup: Task<Void, Never>?
    @ObservationIgnored private var nudgeObserver: (any NSObjectProtocol)?
    /// The app became active: once the sync that follows has pulled, the offer to continue elsewhere is looked for.
    @ObservationIgnored private var activation = false
    /// When the places of the books being read go out.
    @ObservationIgnored private var stops: ReadingStops = {
        var stops = ReadingStops()
        // A test stand's clock override (`-standTimeScale`); 1 for every reader.
        stops.timeScale = StandMode.timeScale
        return stops
    }()
    /// iCloud's key-value store, where published places travel ahead of the library; nil where it is not used.
    @ObservationIgnored private var placeStore: UbiquitousPlaceStore?
    @ObservationIgnored private var placeStoreObserver: (any NSObjectProtocol)?
    /// A Handoff activity for a book this device does not have yet: tried again after the next sync, for a short
    /// while only, and dropped once the user opens a book or reads on here.
    @ObservationIgnored private var waitingActivity: (activity: ReadingActivity, since: Date)?
    /// The title of the book a Handoff waits for, while it waits, for the shelf to say so.
    var waitingForHandoff: String?
    /// How long a Handoff waits for its book to arrive.
    static let handoffWait: TimeInterval = 2 * 60
    /// The notice posted when a book asked for from another device arrives. The center is the system's delegate
    /// from launch on, so a tap on a notice that launched the app opens the book.
    @ObservationIgnored private let noticeCenter = SystemNoticeCenter()
    @ObservationIgnored private lazy var notices = ArrivalNotices(center: noticeCenter)
    @ObservationIgnored private var stopObservers: [any NSObjectProtocol] = []
    /// The store's revision after a change that only moved the place in a book being read: no sync for it.
    @ObservationIgnored private var placeOnlyRevision: Int?
    @ObservationIgnored private var seenRevision = 0
    /// Books to open once the files asked for from another device have arrived.
    @ObservationIgnored private var openOnArrival: Set<Book.ID> = []
    /// Books whose request the reader stopped ("Stop Waiting"): looking at their route again asks no device until the
    /// book is opened again or asked for by hand.
    @ObservationIgnored private var stoppedWaiting: Set<Book.ID> = []
    /// CloudKit, the fast channel beside the iCloud folder: heads arrive by silent push within seconds, and
    /// without iCloud Drive it holds the library alone. Nil until started, and where this copy of the app is not
    /// entitled to it (a Mac build signed without iCloud).
    @ObservationIgnored private var cloud: CloudKitStore?
    @ObservationIgnored private var cloudTask: Task<Void, Never>?
    /// The channel switched off, writing what it holds once the sync that may still use it is done. A new channel
    /// on the same folder starts only after it, so two stores never share the folder.
    @ObservationIgnored private var cloudStopping: Task<Void, Never>?
    /// The iCloud account can take CloudKit now, and the library syncs through iCloud; otherwise the folder alone
    /// is used.
    @ObservationIgnored private var cloudAvailable = false
    /// CloudKit holds the library alone (iCloud Drive is off for the app): its pushes tell of every change.
    private(set) var cloudOnly = false
    /// The sync center of the app, for the silent pushes the app delegate receives.
    static weak var current: SyncCenter?
    #if os(iOS) || os(visionOS) || os(tvOS)
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    init(store: LibraryStore, settings: AppSettings, stats: ReadingStats) {
        self.store = store
        self.stats = stats
        self.settings = settings
        support = store.root.deletingLastPathComponent().appendingPathComponent("Sync", isDirectory: true)
        let defaults = Self.defaults
        let device = Self.deviceID(defaults)
        // A device that got its id from a backup of another one counts its statistics anew. The days it came with
        // are kept apart, never cleared: they count until the other device's record of them arrives.
        if device.fresh, defaults.string(forKey: "sync.target") != nil { stats.carryOver() }
        let stamps = defaults.dictionary(forKey: "sync.downloadedAt") as? [String: Double] ?? [:]
        downloadedAt = Dictionary(stamps.compactMap { key, value in UUID(uuidString: key).map { ($0, Date(timeIntervalSince1970: value)) } },
                                  uniquingKeysWith: { a, _ in a })
        engine = SyncEngine(store: store, stats: stats, deviceID: device.id, stateURL: support.appendingPathComponent("state.json"))
        #if DEBUG
        // "-deviceName <name>" names this device to the others, for trying two devices on one Mac.
        if let name = CommandLine.value(after: "-deviceName") { engine.deviceInfo.name = name }
        #endif
        engine.deviceInfo.nm = DeviceInfo.normalized(settings.deviceName)
        engine.continueRule = settings.continueRule
        engine.ruleReleases = Self.ruleReleases
        engine.knownRule = Self.knownRule
        engine.fileRuleEdited = defaults.bool(forKey: Self.ruleEditedKey)
        #if DEBUG
        // "-uiTestRuleQuestion": the file-rule question as another device's rule would raise it; nothing syncs in a
        // test run.
        if UITestMode.isOn, CommandLine.arguments.contains("-uiTestRuleQuestion") {
            let mine = settings.fileRule
            let theirs = mine.freeAfter == 90 ? FileRule(place: mine.place, which: .all, freeAfter: 0)
                                              : FileRule(place: mine.place, which: .current, freeAfter: 90)
            let question = RuleQuestion(theirs: theirs, mine: mine, device: "iPad")
            // "-uiTestRuleQuestionAfter <seconds>" brings it after that pause, over a book opened meanwhile.
            if let after = CommandLine.value(after: "-uiTestRuleQuestionAfter").flatMap(Double.init) {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(after))
                    self?.ruleQuestion = question
                }
            } else {
                ruleQuestion = question
            }
        }
        // "-uiTestChoice": the choice after switching devices over the test shelf, with the row of the book another
        // device was reading (its place on a scene divider) and a short reading there; nothing syncs in a test run.
        // "-uiTestChoiceAfter <seconds>" brings it after that pause, over a book opened meanwhile, as a sync would.
        if UITestMode.isOn, CommandLine.arguments.contains("-uiTestChoice") {
            let after = Double(CommandLine.value(after: "-uiTestChoiceAfter") ?? "") ?? 0
            Task { [weak self] in
                if after > 0 { try? await Task.sleep(for: .seconds(after)) }
                for _ in 0..<100 {
                    guard let self else { return }
                    if let book = self.store.books.first {
                        var place = ReadingPosition(chapter: 2, block: 3, fractionInChapter: 0.2, chapterTitle: "III", snippet: "* * *")
                        place.bookFraction = 0.03
                        var short = place
                        short.chapter = 3
                        short.chapterTitle = "IV"
                        short.snippet = "The voice went on into the night"
                        short.bookFraction = 0.05
                        self.choice = ContinueChoice(book: nil, options: [
                            ContinueOption(kind: .otherBook, book: book.id, device: "m000000001", deviceName: "Stand Mac", deviceKind: "mac",
                                           at: .now - 180, position: place, fraction: 0.03, chapter: "III", words: ""),
                            ContinueOption(kind: .brief(ahead: true), book: book.id, device: "d000000001", deviceName: "iPhone Duo",
                                           deviceKind: "iphone", at: .now - 60, position: short, fraction: 0.05, chapter: "IV",
                                           words: short.snippet),
                        ])
                        // "-uiTestChoiceInBook": the choice about that book itself, with two devices' places to
                        // continue from besides the short reading, so each can be forgotten.
                        if CommandLine.arguments.contains("-uiTestChoiceInBook") {
                            var ahead = short
                            ahead.chapter = 5
                            ahead.chapterTitle = "VI"
                            ahead.snippet = "Morning came grey over the harbour"
                            ahead.bookFraction = 0.12
                            self.choice = ContinueChoice(book: book.id, options: [
                                ContinueOption(kind: .brief(ahead: true), book: book.id, device: "d000000001", deviceName: "iPhone Duo",
                                               deviceKind: "iphone", at: .now - 60, position: short, fraction: 0.05, chapter: "IV",
                                               words: short.snippet),
                                ContinueOption(kind: .ahead, book: book.id, device: "m000000001", deviceName: "Stand Mac", deviceKind: "mac",
                                               at: .now - 180, position: ahead, fraction: 0.12, chapter: "VI", words: ahead.snippet),
                                ContinueOption(kind: .behind, book: book.id, device: "p000000001", deviceName: "Test iPad", deviceKind: "ipad",
                                               at: .now - 3600, position: place, fraction: 0.03, chapter: "III", words: ""),
                            ])
                        }
                        // "-uiTestChoiceDropped <seconds>": that long after, the book goes to Dropped as a sync from
                        // another device would put it, so the card is seen to follow a status change.
                        if let wait = CommandLine.value(after: "-uiTestChoiceDropped").flatMap(Double.init) {
                            try? await Task.sleep(for: .seconds(wait))
                            self.store.setStatus(.dropped, for: [book.id])
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
        // "-uiTestAccountChangeAfter <seconds>": the question about another iCloud account after that pause, over a
        // book opened meanwhile, as a change of account would bring it; answering it only puts it away.
        if UITestMode.isOn, let after = CommandLine.value(after: "-uiTestAccountChangeAfter").flatMap(Double.init) {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(after))
                self?.accountChange = AccountChange(old: "", new: Self.testAccount, identity: Data())
            }
        }
        // "-uiTestPeers": two other devices in Settings › Sync › Devices, heard from in turn every second, as a
        // library in use shows them; nothing syncs in a test run.
        if UITestMode.isOn, CommandLine.arguments.contains("-uiTestPeers") {
            Task { [weak self] in
                for tick in 0..<120 {
                    let now = Date.now
                    let duo = SyncPeer(device: "b000000001", name: "iPhone Duo", kind: "iphone", lastSeen: tick.isMultiple(of: 2) ? now : now - 30)
                    let pad = SyncPeer(device: "a000000001", name: "iPad Pro 11-inch (M5)", kind: "ipad", lastSeen: tick.isMultiple(of: 2) ? now - 30 : now)
                    self?.peers = [duo, pad].sorted(by: SyncPeer.stableOrder)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        #endif
        seenRevision = store.revision
        refreshMissing(force: true)
        noticeCenter.opened = { [weak self] id in self?.openArrived(id) }
        watchNetworkCost()
    }

    // MARK: The Sync button

    /// The watched folders, which the Sync button checks too.
    @ObservationIgnored weak var watched: WatchedFolders?

    /// One run of the Sync button at a time; a second press joins it.
    @ObservationIgnored private(set) lazy var buttonRun = SyncButtonRun(steps: .init(
        publishPlaces: { [weak self] in
            guard let self else { return }
            // The places of the books being read, held on this device so far, go with this pass.
            engine.placesDue.formUnion(engine.heldPlaces)
        },
        syncs: { [weak self] in self?.isOn ?? false },
        corePass: { [weak self] in await self?.passAndWait() },
        checkFolders: { [weak self] in
            guard let self, let watched, !watched.folders.isEmpty else { return 0 }
            let report = await watched.checkNow(into: store, grouping: settings.grouping)
            return report.map { $0.added + $0.attached } ?? 0
        }))

    /// What the last press of the Sync button found, kept up to date by the passes after it.
    private(set) var lastResult: SyncResult?

    /// Whether this device has a Sync button: the library syncs, or would but for this build, or folders are watched.
    func offersButton(folders: Bool) -> Bool {
        isOn || folders || (Self.disabledLocally && settings.librarySync != .off)
    }

    /// Whether books can be kept in storage for every device ("Keep in Storage"): the library syncs, or would but
    /// for this build, which then shows the same choices and only sends nothing.
    var offersKeeping: Bool {
        isOn || (Self.disabledLocally && settings.librarySync != .off)
    }

    /// The Sync button, ⌘R, pull to refresh, the Sync menu and "Check now": publishes the open book's place, syncs
    /// and waits for it, checks the watched folders and waits for them, sends what they brought, and tells honestly
    /// what is still on its way.
    @discardableResult
    func runButton() async -> SyncResult {
        // A press that joins a run keeps counting the covers that run fetched.
        if !buttonRun.isRunning { coversFetchedInRun = 0 }
        let outcome = await buttonRun.run()
        var result = SyncResult(date: .now, finished: outcome.finished, syncs: isOn, imported: outcome.imported,
                                coversFetched: coversFetchedInRun)
        await fillMoving(&result)
        lastResult = result
        if !outcome.finished { Task { [weak self] in await self?.settleAfterCap() } }
        return result
    }

    /// A press gave up waiting at the cap: once the run is over, the result says what it really did, instead of
    /// "Still syncing…" until the next press.
    private func settleAfterCap() async {
        let end = await buttonRun.untilOver()
        guard var result = lastResult, !result.finished, !buttonRun.isRunning else { return }
        result.finished = end.finished
        result.imported = end.imported
        result.coversFetched = coversFetchedInRun
        await fillMoving(&result)
        lastResult = result
    }

    /// Covers that came down in the passes since the Sync button was pressed.
    @ObservationIgnored private var coversFetchedInRun = 0

    /// What is still on its way and what went wrong, into `result`, from what this device knows now.
    private func fillMoving(_ result: inout SyncResult) async {
        result.syncs = isOn
        result.foldersUnreachable = watched?.unreachable.count ?? 0
        guard isOn else {
            result.stillGoingUp = 0
            result.storageFull = false
            result.problem = nil
            return
        }
        result.stillGoingUp = await stillGoingUp()?.count ?? 0
        result.storageFull = engine.uploadError == .full
        result.problem = setupProblem ?? engine.lastError.map { describe($0) }
    }

    /// The books the user added whose files have not reached the storage yet; nil before the first sync.
    func stillGoingUp() async -> [Book.ID]? {
        guard isOn else { return [] }
        return await engine.booksStillGoingUp { goesUp($0) }
    }

    /// Whether a book's files go up to the storage: what the last sync's uploads took (`SyncEngine.filesGoUp`), or
    /// before the first one, every book while the files live in a storage and the open ones otherwise.
    private func goesUp(_ book: Book) -> Bool {
        engine.filesGoUp(book.id) ?? (settings.filesPlace != .devices || currentBooks().contains(book.id))
    }

    /// Runs a pass with the storage, or joins the one running, and returns once no pass runs.
    private func passAndWait() async {
        guard isOn else { return }
        // The user asked: it goes even while a failed try waits out its backoff.
        request(.user)
        while let running { await running.value }
    }

    /// A cover came on screen or left it. In Low Data Mode only covers on screen come down, so one coming on
    /// screen without its file here asks for a sync a moment later.
    func coverOnScreen(_ id: Book.ID, _ shown: Bool) {
        guard shown else {
            engine.visibleBooks.remove(id)
            return
        }
        guard engine.visibleBooks.insert(id).inserted else { return }
        guard isOn, networkIsConstrained, let book = store.book(id), let url = store.coverURL(for: book),
              !FileManager.default.fileExists(atPath: url.path) else { return }
        coverPass?.cancel()
        coverPass = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            coverPass = nil
            request()
        }
    }

    /// A tap on the notice of a book that arrived: the shelf opens it.
    private func openArrived(_ id: Book.ID) {
        guard let book = store.book(id), !needsFiles(book) else { return }
        arrived = id
    }

    // MARK: Device

    /// This device's id in the sync folder. It is kept with a mark of the device it was made on, so a copy that
    /// came with a backup or a migration to another device gets an id of its own there; `fresh` is true then.
    private static func deviceID(_ defaults: UserDefaults) -> (id: String, fresh: Bool) {
        #if DEBUG
        // "-deviceID <id>" makes this run another device, for trying two devices against one sync folder.
        if let forced = CommandLine.value(after: "-deviceID") { return (forced, false) }
        #endif
        let mark = deviceMark()
        let saved = defaults.string(forKey: "sync.deviceID")
        if let saved {
            guard let mark else { return (saved, false) }
            switch defaults.string(forKey: "sync.deviceMark") {
            case mark:
                return (saved, false)
            case nil:
                // Made before ids carried a mark: it stays and gets this device's.
                defaults.set(mark, forKey: "sync.deviceMark")
                return (saved, false)
            default:
                break
            }
        }
        let made = UUID().uuidString
        defaults.set(made, forKey: "sync.deviceID")
        if let mark { defaults.set(mark, forKey: "sync.deviceMark") }
        return (made, saved != nil)
    }

    /// Something that tells this device from others and does not move with a backup; nil when it is not known yet.
    private static func deviceMark() -> String? {
        #if os(iOS) || os(visionOS) || os(tvOS)
        return UIDevice.current.identifierForVendor?.uuidString
        #elseif os(macOS)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return value as? String
        #else
        return nil
        #endif
    }

    /// True for a build made with `SYNC_DISABLED_LOCALLY`, which a development Mac sets for its own debug builds in
    /// `Config/Local.xcconfig`: such a copy never syncs, so it cannot touch the library the reader keeps at home.
    /// A test stand (`StandMode`) still syncs there: its own library, with the test WebDAV server only.
    static let disabledLocally: Bool = {
        #if SYNC_DISABLED_LOCALLY
        !StandMode.isOn
        #else
        false
        #endif
    }()

    /// True when the library is synced anywhere.
    var isOn: Bool { !Self.disabledLocally && (debugRoot != nil || settings.librarySync != .off) }

    // MARK: Triggers

    /// Launch: starts watching for changes and syncs once.
    func start() {
        guard !started, !Self.disabledLocally else { return }
        started = true
        #if DEBUG
        // "-syncFolder <path>" syncs the library with that folder without the picker; a relative path is inside
        // Documents. With it, "-filesFolder <path>" keeps the book files in another folder, as on a server, and
        // "-filesOnDevices" keeps them only on the devices.
        let arguments = ProcessInfo.processInfo.arguments
        func folder(after flag: String) -> URL? {
            guard let path = CommandLine.value(after: flag) else { return nil }
            #if os(tvOS)
            // Documents refuses writes on an Apple TV.
            let documents = StorageFolder.base
            #else
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            #endif
            let root = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : documents.appendingPathComponent(path, isDirectory: true)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return root
        }
        debugRoot = folder(after: "-syncFolder")
        if debugRoot != nil {
            debugFiles = folder(after: "-filesFolder")
            debugFilesOnDevices = arguments.contains("-filesOnDevices")
        }
        #endif
        // Signing out of iCloud stops the sync there; another account is another library.
        identityObserver = NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.identityChanged() }
        }
        startSettingChanges()
        observe()
        observeStops()
        Self.current = self
        setup = Task {
            await lookUpICloud()
            await startCloudKit()
            startPlaceStore()
            request()
        }
    }

    /// Looks for the app's iCloud folder again, for the settings to show what is true now.
    func checkICloud() async {
        guard !engine.syncing else { return }
        await lookUpICloud()
    }

    private func identityChanged() {
        container = nil
        iCloud = .unknown
        Task {
            await lookUpICloud()
            await checkCloudKit()
            startPlaceStore()
            request()
        }
    }

    // MARK: CloudKit

    /// Reacts when CloudKit is switched on or off in Settings, Features.
    func setCloudKit(enabled: Bool) {
        if enabled {
            Task {
                await startCloudKit()
                if isOn { request() }
            }
        } else {
            cloudTask?.cancel()
            cloudTask = nil
            let old = cloud
            cloud = nil
            if let old {
                let sync = running
                let previous = cloudStopping
                cloudStopping = Task {
                    await previous?.value
                    await sync?.value
                    await old.flush()
                }
            }
            cloudAvailable = false
            cloudKit = nil
            cloudOnly = false
            if isOn { request() }
        }
    }

    /// Starts the CloudKit channel once, while the library syncs through iCloud.
    private func startCloudKit() async {
        // The fast CloudKit channel is made only while its feature is on (Settings, Features).
        // Never in a UI test run: nothing syncs there, and a simulator build signed without a team has no CloudKit
        // container (CKContainer throws).
        guard !Self.disabledLocally, !StandMode.isOn, !UITestMode.isOn, debugRoot == nil, settings.librarySync == .iCloud,
              Features.shared.isOn(.cloudKit) else { return }
        if cloud == nil, let stopping = cloudStopping {
            await stopping.value
            if cloudStopping == stopping { cloudStopping = nil }
            guard settings.librarySync == .iCloud, Features.shared.isOn(.cloudKit) else { return }
        }
        if cloud == nil {
            guard SystemCloudKitTransport.isEntitled else { return }
            let store = CloudKitStore(root: support.appendingPathComponent("CloudKit", isDirectory: true), transport: SystemCloudKitTransport())
            cloud = store
            await store.start()
            let changes = store.changes
            cloudTask = Task { [weak self] in
                for await _ in changes { self?.pushed() }
            }
            #if os(iOS) || os(visionOS) || os(tvOS)
            UIApplication.shared.registerForRemoteNotifications()
            #elseif os(macOS)
            // CloudKit's silent pushes, where the Mac gets them; the minute's poll stays either way.
            NSApplication.shared.registerForRemoteNotifications()
            #endif
        }
        await checkCloudKit()
    }

    /// Whether the account takes CloudKit now: signed out, the library goes on through the folder alone, and what
    /// waits for CloudKit stays until the account is back.
    private func checkCloudKit() async {
        guard let cloud else {
            cloudAvailable = false
            cloudKit = nil
            return
        }
        cloudAvailable = await cloud.checkAccount() == .available
        cloudKit = await cloud.status
    }

    /// How the CloudKit channel is doing, in plain words; nil when all is well or it is not used.
    var cloudKitProblem: String? {
        switch cloudKit {
        case nil, .starting?, .ready?:
            return nil
        case .waiting?:
            return String(localized: "Waiting for iCloud. Changes go out when the connection is back.")
        case .signedOut?:
            return String(localized: "iCloud isn't signed in. Changes through iCloud wait on this device until you sign in again.")
        case .full?:
            return String(localized: "Your iCloud storage is full. Changes wait on this device until there is room.")
        case .tooLarge?:
            return String(localized: "A file is too large for iCloud. The rest of the library still syncs.")
        case .failed?:
            // CloudKit's own message is written for developers ("Cannot create new type … in production schema");
            // the reader only needs to know that nothing is lost.
            return String(localized: "iCloud didn't accept the latest changes. They stay on this device and go out with a later sync.")
        }
    }

    // MARK: Key-value store

    /// Starts iCloud's key-value store for places while the library syncs through iCloud, where the app is
    /// entitled to it; another device's change to its key brings a sync within a moment.
    private func startPlaceStore() {
        let wanted = !Self.disabledLocally && !StandMode.isOn && !UITestMode.isOn && debugRoot == nil
            && settings.librarySync == .iCloud && UbiquitousPlaceStore.isEntitled
        guard wanted else {
            engine.placeStore = nil
            placeStore = nil
            if let placeStoreObserver { NotificationCenter.default.removeObserver(placeStoreObserver) }
            placeStoreObserver = nil
            return
        }
        guard placeStore == nil else { return }
        let store = UbiquitousPlaceStore()
        placeStore = store
        engine.placeStore = store
        placeStoreObserver = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                                                    object: nil, queue: .main) { [weak self] note in
            let keys = UbiquitousPlaceStore.changedKeys(note)
            Task { @MainActor in self?.placesChanged(keys) }
        }
        store.synchronize()
    }

    /// Another device's published places came through the key-value store: a sync takes them in.
    private func placesChanged(_ keys: [String]?) {
        guard keys?.contains(where: { AcceleratedPlaces.device(ofKey: $0) != nil }) ?? true else { return }
        pushed()
    }

    /// The library's backend with CloudKit beside the folder, when CloudKit can be used.
    private func withCloudKit(_ folder: (any SyncBackend)?) -> (any SyncBackend)? {
        guard Features.shared.isOn(.cloudKit), let cloud, cloudAvailable else { return folder }
        // Book files stay in the folder alone when there is one: a second copy in CloudKit would count twice against
        // the user's iCloud storage. Covers go to CloudKit too: small, shown on every device, and the
        // only copy a device with iCloud Drive off for the app can read. Without a folder CloudKit holds them all.
        return CloudKitLibraryBackend(cloud: cloud, folder: folder, coverAssets: true, fileAssets: false)
    }

    /// A silent push of CloudKit: what changed is fetched, and a sync takes it in while the system allows.
    func remoteNotification() async -> Bool {
        guard isOn, Features.shared.isOn(.cloudKit), let cloud, cloudAvailable else { return false }
        await cloud.fetch()
        stir()
        request(.told)
        await running?.value
        return true
    }

    // MARK: Key-value nudge

    /// iCloud's key-value store as a nudge between devices: after a sync sends something, this device
    /// writes the time to its own key, and the others sync once on hearing of it. It carries no data, so it works for
    /// a library on a server too, wherever the app may use the store.
    private func startNudges() {
        let wanted = isOn && !Self.disabledLocally && !StandMode.isOn && !UITestMode.isOn && debugRoot == nil
            && UbiquitousPlaceStore.isEntitled
        guard wanted else {
            if let nudgeObserver { NotificationCenter.default.removeObserver(nudgeObserver) }
            nudgeObserver = nil
            return
        }
        guard nudgeObserver == nil else { return }
        nudgeObserver = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                                               object: nil, queue: .main) { [weak self] note in
            let keys = UbiquitousPlaceStore.changedKeys(note)
            Task { @MainActor in self?.nudgesChanged(keys) }
        }
        NSUbiquitousKeyValueStore.default.synchronize()
    }

    /// The key-value store changed: another device's nudge for this library starts a sync.
    private func nudgesChanged(_ keys: [String]?) {
        let kv = NSUbiquitousKeyValueStore.default
        guard SyncNudge.heard(changed: keys, all: Array(kv.dictionaryRepresentation.keys), me: engine.deviceID,
                              library: engine.libraryID, read: { kv.data(forKey: $0) }) else { return }
        pushed()
    }

    /// Tells the other devices that this sync sent something.
    private func nudge(after report: SyncReport?) {
        guard nudgeObserver != nil, let report, SyncNudge.worthTelling(report), let library = engine.libraryID else { return }
        let kv = NSUbiquitousKeyValueStore.default
        kv.set(SyncNudge(library: library, at: .now).data(), forKey: SyncNudge.key(device: engine.deviceID))
        kv.synchronize()
    }

    /// Finds the app's iCloud folder and notes the account it belongs to.
    @discardableResult
    private func lookUpICloud() async -> URL? {
        // A test stand or a UI test run never looks at iCloud.
        guard !StandMode.isOn, !UITestMode.isOn else { return nil }
        let found = await ICloudFolder.look()
        let defaults = Self.defaults
        if let identity = found.identity {
            if let saved = defaults.data(forKey: "sync.iCloudIdentity"), !ICloudFolder.sameAccount(saved, identity) {
                await accountSwitched(from: saved, to: identity)
            } else {
                defaults.set(identity, forKey: "sync.iCloudIdentity")
            }
        }
        container = found.documents
        iCloud = found.documents != nil ? .available : found.identity == nil ? .signedOut : .unavailable
        return found.documents
    }

    /// Why the app's iCloud folder can't be used, in plain words; nil when it can.
    var iCloudProblem: String? {
        switch iCloud {
        case .available, .unknown:
            return nil
        case .signedOut:
            #if os(macOS)
            return String(localized: "iCloud isn't on for this Mac. Sign in to iCloud and turn on iCloud Drive in System Settings, or choose another place for the library.")
            #else
            return String(localized: "iCloud isn't on for this device. Sign in to iCloud and turn on iCloud Drive in Settings, or choose another place for the library.")
            #endif
        case .unavailable:
            #if os(macOS)
            return String(localized: "This copy of the app can't use its own iCloud folder. Choose a folder in iCloud Drive instead.")
            #else
            return String(localized: "The app's iCloud folder can't be used: iCloud Drive may be off for Just Read. Turn it on in Settings, iCloud, or choose a folder instead.")
            #endif
        }
    }

    /// Pulls while the app's timers run: on becoming active, on change notifications, and on an adaptive timer (`SyncCadence`).
    func keepSyncing() async {
        active = true
        activation = true
        // The head says the app is in front: a book asked of this device is served by it first.
        engine.foreground = true
        watch?.start()
        placeStore?.synchronize()
        stir()
        lastPoll = .now
        if isOn { request(.foreground) }
        while !Task.isCancelled {
            let since = lastStir.map { Date.now.timeIntervalSince($0) }
            guard let interval = cadence.pollInterval(channel, presence: presence, sinceStir: since) else { break }
            let wait = (lastPoll ?? .now).addingTimeInterval(interval).timeIntervalSinceNow
            if wait > 0 {
                await sleepPoll(wait)
                continue
            }
            lastPoll = .now
            if isOn { request(.poll) }
        }
    }

    /// Sleeps until the next look, or until something changes the pace (`pokePoll`).
    private func sleepPoll(_ seconds: Double) async {
        let sleeper = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        pollSleeper = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
    }

    /// The pace may have changed: the poll works out its next look again.
    private func pokePoll() { pollSleeper?.cancel() }

    /// A change was seen or sent, or the app came to the front: a polled store is looked at often for a while.
    private func stir() {
        lastStir = .now
        pokePoll()
    }

    /// How this device hears of other devices' changes: iCloud's watch of the app's own folder or CloudKit holding
    /// the library alone tell of every change; CloudKit beside a folder does not (a Mac without CloudKit writes only
    /// to the folder); a server or a chosen folder tells of none.
    private var channel: SyncCadence.Channel {
        guard watch != nil || (cloudOnly && cloudAvailable) else { return .polled }
        return !cloudOnly && cloudAvailable ? .partlyTold : .told
    }

    /// Whether the library's store needs the network for a pass: a server. A folder in iCloud Drive syncs offline and
    /// iCloud uploads it later; CloudKit queues what a pass records and sends it once the network is back.
    private var needsNetwork: Bool {
        guard debugRoot == nil else { return false }
        return settings.librarySync == .webDAV || settings.librarySync == .smb
    }

    /// Waiting calmly for a connection: the network is down, or the store that worked before is out of reach
    /// (a home server away from home). Not an error; changes keep queueing here and go out once it is back.
    var waitsForConnection: Bool {
        guard isOn else { return false }
        return !reach.networkUp || (reach.failures > 0 && engine.lastSync != nil)
    }

    #if os(iOS) || os(visionOS) || os(tvOS)
    /// The identifier of the background refresh, as `BGTaskSchedulerPermittedIdentifiers` names it.
    nonisolated static let refreshTaskID = (Bundle.main.bundleIdentifier ?? "JustReadListen") + ".sync"

    /// Asks the system for a background refresh a while from now, while the library syncs.
    func scheduleBackgroundRefresh() {
        guard isOn, !UITestMode.isOn else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = Date.now.addingTimeInterval(cadence.backgroundRefresh)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Self.log.notice("Background refresh not scheduled: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A background refresh the system granted (`BGAppRefreshTask`): what CloudKit holds is fetched and one sync
    /// runs, which also records copies whose upload iCloud finished meanwhile; then the next refresh is asked for.
    /// A launch into the background starts the sync first.
    func backgroundRefresh() async {
        guard !UITestMode.isOn else { return }
        scheduleBackgroundRefresh()
        if !started { start() }
        await setup?.value
        guard isOn else { return }
        if let cloud, cloudAvailable { await cloud.fetch() }
        request(.told)
        await running?.value
    }
    #endif

    /// Leaving the app: the places of the books being read go out, and a change still waiting goes now, while
    /// there is time.
    func leaving() {
        noteSettingChanges()
        active = false
        engine.foreground = false
        if let cloud { Task { await cloud.flush() } }
        activation = false
        watch?.stop()
        // A change made while a sync runs goes in another pass right after it.
        if running != nil, changedInSync { again = true }
        let waiting = pending != nil
        pending?.cancel()
        pending = nil
        firstChange = nil
        firstExplicit = nil
        publishHeld(orSync: waiting)
    }

    /// One scene left the front while others may stay (iPad, a Mac window closed): the places read in it go out.
    /// Leaving the app is told once, by its owner (`leaving`, iOS).
    func sceneLeft() {
        noteSettingChanges()
        if let cloud { Task { await cloud.flush() } }
        publishHeld()
    }

    /// The places of the books being read go out: reading stopped. The readers save their places as the app
    /// leaves, a moment before this runs.
    private func publishHeld(orSync: Bool = false) {
        Task { @MainActor in
            // The page on screen in every open book counts now (`readingStopped` does it for one book).
            for id in self.openBooks.keys { self.engine.readingSettled(id) }
            let books = self.engine.heldPlaces
            let held = self.stops.stoppedAll(held: &self.engine.heldPlaces)
            self.engine.placesDue.formUnion(books)
            if held || orSync { self.request() }
        }
    }

    /// The screen locked, or the Mac is going to sleep, while the app may still be in front: the open readers save
    /// their places, and the places go out now.
    func readingStoppedEverywhere() {
        NotificationCenter.default.post(name: .readingStops, object: nil)
        let waiting = pending != nil
        pending?.cancel()
        pending = nil
        firstChange = nil
        firstExplicit = nil
        publishHeld(orSync: waiting)
    }

    /// The screen unlocked or the Mac woke while the app was in front: coming back is not reading, and the places
    /// other devices left are looked for.
    func readingMayResume() {
        NotificationCenter.default.post(name: .readingResumes, object: nil)
        guard isOn, active else { return }
        activation = true
        placeStore?.synchronize()
        request()
    }

    /// The system's word of the screen locking and the Mac sleeping; scene phases do not tell of these while the
    /// app stays in front.
    private func observeStops() {
        func on(_ name: Notification.Name, center: NotificationCenter = .default, _ action: @escaping @MainActor (SyncCenter) -> Void) {
            stopObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
            })
        }
        #if os(iOS) || os(visionOS) || os(tvOS)
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { $0.readingStoppedEverywhere() }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { $0.readingMayResume() }
        #elseif os(macOS)
        let workspace = NSWorkspace.shared.notificationCenter
        on(NSWorkspace.willSleepNotification, center: workspace) { $0.readingStoppedEverywhere() }
        on(NSWorkspace.screensDidSleepNotification, center: workspace) { $0.readingStoppedEverywhere() }
        on(NSWorkspace.sessionDidResignActiveNotification, center: workspace) { $0.readingStoppedEverywhere() }
        on(NSWorkspace.didWakeNotification, center: workspace) { $0.readingMayResume() }
        on(NSWorkspace.screensDidWakeNotification, center: workspace) { $0.readingMayResume() }
        on(NSWorkspace.sessionDidBecomeActiveNotification, center: workspace) { $0.readingMayResume() }
        // The screen locked by hand or by the screen saver.
        on(Notification.Name("com.apple.screenIsLocked"), center: DistributedNotificationCenter.default()) { $0.readingStoppedEverywhere() }
        on(Notification.Name("com.apple.screenIsUnlocked"), center: DistributedNotificationCenter.default()) { $0.readingMayResume() }
        #endif
    }

    #if os(macOS)
    /// Another app came to the front: reading stopped, though the window may stay in sight and keep syncing.
    func resignedActive() {
        noteSettingChanges()
        publishHeld()
    }

    /// The app came to the front again: a pull, then the offer to continue elsewhere is looked for.
    func becameActive() {
        guard isOn, active else { return }
        activation = true
        request()
    }
    #endif

    /// iCloud told of a change to a head: a pull follows a moment later, once a burst of changes is over.
    private func pushed() {
        guard isOn, active else { return }
        stir()
        pushPending?.cancel()
        pushPending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            pushPending = nil
            request()
        }
    }

    /// The watch on the heads and covers of the library in the app's iCloud folder at `root`, made once: another
    /// device's change, or a cover landing here, starts a sync.
    private func changeWatch(for root: URL) -> UbiquitousChangeWatch {
        if let watch, watch.root == root { return watch }
        dropWatch()
        // `library.json` too: a new device makes no library while iCloud lists one not downloaded yet.
        let made = UbiquitousChangeWatch(root: root, folders: ["heads", "covers"], files: ["library.json"])
        watch = made
        let changes = made.changes
        watchTask = Task { [weak self] in
            for await _ in changes { self?.pushed() }
        }
        if active { made.start() }
        return made
    }

    private func dropWatch() {
        watch?.stop()
        watch = nil
        watchTask?.cancel()
        watchTask = nil
    }

    /// "Sync now", or a change in the setup: it goes whatever the backoff says. With this account kept separate,
    /// the question is asked again.
    func syncNow() {
        if accountChange == nil, accountPaused, let separate = keptSeparate,
           let identity = Self.defaults.data(forKey: "sync.iCloudIdentity") {
            accountChange = AccountChange(old: "", new: separate, identity: identity)
            return
        }
        request(.user)
    }

    // MARK: Another iCloud account

    /// The key this device keeps an account's state under: the same for every token of that account.
    private func accountKey(_ identity: Data) -> String {
        let defaults = Self.defaults
        var known = defaults.dictionary(forKey: "sync.accounts") as? [String: Data] ?? [:]
        if let key = known.first(where: { ICloudFolder.sameAccount($0.value, identity) })?.key { return key }
        let key = SyncEngine.accountKey(identity)
        known[key] = identity
        defaults.set(known, forKey: "sync.accounts")
        return key
    }

    /// Another iCloud account is signed in. A library elsewhere (a server) is not in iCloud: nothing to ask. An
    /// account this device synced before gets its own state back, with what waited to be sent there. Any other is
    /// asked about first, while sync pauses.
    private func accountSwitched(from saved: Data, to identity: Data) async {
        let defaults = Self.defaults
        guard debugRoot == nil, settings.librarySync == .iCloud else {
            defaults.set(identity, forKey: "sync.iCloudIdentity")
            return
        }
        if let asked = accountChange, ICloudFolder.sameAccount(asked.identity, identity) { return }
        let old = accountKey(saved), new = accountKey(identity)
        // Nothing of the account kept separate is in place: there is nothing of it to keep aside.
        let before = keptSeparate == old ? "" : old
        if engine.hasAccountArchive(new) {
            await running?.value
            var restored = false
            do {
                if !before.isEmpty { try await engine.archiveAccount(before) }
                restored = try engine.restoreAccount(new)
            } catch {
                Self.log.error("Taking back the state of an account failed: \(error.localizedDescription, privacy: .public)")
            }
            if restored {
                keptSeparate = nil
                accountChange = nil
                whereabouts = [:]
                settingsBase = nil
                defaults.set(identity, forKey: "sync.iCloudIdentity")
                return
            }
        }
        accountChange = AccountChange(old: before, new: new, identity: identity)
    }

    /// The reader's answer about the account. The state of the account before is kept aside first, with every edit
    /// not sent yet; if that fails, nothing changes and the question stays.
    func answerAccountChange(_ choice: AccountChoice) {
        guard let change = accountChange else { return }
        #if DEBUG
        // The test question ("-uiTestAccountChangeAfter") changes nothing.
        if UITestMode.isOn, change.new == Self.testAccount {
            accountChange = nil
            return
        }
        #endif
        Task {
            await running?.value
            do {
                if !change.old.isEmpty { try await engine.archiveAccount(change.old) }
            } catch {
                Self.log.error("Keeping the state of the account before failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            whereabouts = [:]
            settingsBase = nil
            switch choice {
            case .join:
                engine.joinAccountLibrary()
                keptSeparate = nil
            case .thisDeviceOnly:
                keptSeparate = nil
                settings.librarySync = .off
                stop()
            case .separate:
                keptSeparate = change.new
            }
            Self.defaults.set(change.identity, forKey: "sync.iCloudIdentity")
            accountChange = nil
            request()
        }
    }

    // MARK: Recently Deleted

    /// Devices heard from lately that run a build without Recently Deleted: they delete a removed book's files at
    /// once and make it gone after 30 days. Empty while sync is off.
    private(set) var olderDevices: [BookWhereabouts.DeviceCopy] = []

    /// Deletes what in Recently Deleted is over: once the library has it gone for good, or, with sync off, a week
    /// after its time. Then reads which devices run an older build.
    func tidyRecentlyDeleted() async {
        guard isOn, started else {
            store.purgeRecentlyDeleted(now: .now) { _ in nil }
            olderDevices = []
            return
        }
        let ids = store.recentlyDeleted.map(\.id)
        if !ids.isEmpty, let lives = await engine.libraryLife(of: ids) {
            store.purgeRecentlyDeleted(now: .now) { lives[$0] }
        }
        olderDevices = await engine.olderDevices()
    }

    /// The devices among those holding this book's files that delete it at once on a Remove (an older build).
    func olderHolders(of book: Book) async -> [BookWhereabouts.DeviceCopy] {
        guard isOn else { return [] }
        return await engine.whereabouts(of: book).devices.filter(\.deletesAtOnce)
    }

    /// "This device only": nothing more is sent; what is on the device stays.
    func stop() {
        pending?.cancel()
        pending = nil
        firstChange = nil
        firstExplicit = nil
        setupProblem = nil
        dropWatch()
    }

    /// Why a sync is asked for, which decides whether it waits out a backoff.
    enum Trigger {
        /// A change here, a poll, or another device's word through a folder or the key-value store: waits out the
        /// backoff and the network.
        case change, poll
        /// The app came to the front, or CloudKit told of a change: one try even during a backoff, never offline.
        case foreground, told
        /// The user asked: it always goes.
        case user
    }

    private func request(_ trigger: Trigger = .change) {
        // A UI test run talks to no storage, whatever its settings show.
        guard isOn, !accountPaused, !UITestMode.isOn else { return }
        switch trigger {
        case .change, .poll:
            guard reach.mayTry(now: .now, needsNetwork: needsNetwork) else { return waitForRetry() }
        case .foreground, .told:
            guard reach.networkUp || !needsNetwork else { return waitForRetry() }
        case .user:
            break
        }
        if running != nil {
            again = true
            return
        }
        running = Task { await runAll() }
    }

    /// A try held back by the backoff goes when it ends; one held back by the network goes when the network is back
    /// (`reconnected`). One waiting try at most, so changes made meanwhile never pile up into a storm.
    private func waitForRetry() {
        guard retryTask == nil, reach.networkUp || !needsNetwork, let at = reach.retryAt else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            retryTask = nil
            request(.change)
        }
    }

    private func runAll() async {
        syncing = true
        defer { syncing = false }
        #if os(iOS) || os(visionOS) || os(tvOS)
        // A sync started just before leaving the app gets the time the system allows to finish. When that time
        // is up, the sync stops and the task ends, so the system suspends the app instead of ending it.
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Sync") { [weak self] in
                self?.running?.cancel()
                self?.endBackgroundTask()
            }
        }
        defer { endBackgroundTask() }
        #endif
        repeat {
            again = false
            await syncOnce()
            reach.tried(absent: lastPassAbsent, now: .now, cadence: cadence, unit: Double.random(in: 0..<1))
            if !lastPassAbsent {
                retryTask?.cancel()
                retryTask = nil
            }
        } while again && isOn && !Task.isCancelled && !lastPassAbsent
        // The store is out of reach: what is still to send waits for the next try, after the backoff.
        if lastPassAbsent, again {
            again = false
            waitForRetry()
        }
        // What the syncs wrote goes to CloudKit while the app still has the time.
        if Features.shared.isOn(.cloudKit), let cloud, cloudAvailable {
            await cloud.send()
            cloudKit = await cloud.status
        }
        running = nil
    }

    #if os(iOS) || os(visionOS) || os(tvOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    /// Passes run since the app started, those that failed or found no library too: after the first, the shelf holds
    /// what the library held when it was read.
    @ObservationIgnored private(set) var passesSinceLaunch = 0

    /// Returns once the first pass of this launch is over, at once when the library does not sync. Gives up after
    /// `limit`, so a library out of reach never stops the watched folders for good (a file added meanwhile is named by
    /// its bytes, and the sync keeps one book of it).
    func waitForFirstPass(limit: Duration = .seconds(120)) async {
        let start = ContinuousClock.now
        while isOn, passesSinceLaunch == 0, ContinuousClock.now - start < limit, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func syncOnce() async {
        defer { passesSinceLaunch += 1 }
        lastAttempt = .now
        lastPassAbsent = false
        // The key-value store follows the setup: used while the library syncs through iCloud.
        startPlaceStore()
        startNudges()
        // A book whose page rested a while stopped being read, though nothing said so (a Mac left open). The
        // reader's own timer publishes it on time; this catches a place no reader is left to publish.
        stops.idleInterval = TimeInterval(settings.placePause)
        stops.voiceInterval = TimeInterval(settings.voicePlacePause)
        let knewLibrary = engine.libraryID != nil
        engine.placesDue.formUnion(stops.idle(at: .now, held: &engine.heldPlaces))
        guard let places = await places() else {
            filesProblem = nil
            // An SMB share that is not mounted is away, as a server out of reach is.
            lastPassAbsent = serverNotConnected
            return
        }
        noteTarget()
        // On becoming active, what CloudKit holds that the silent pushes did not bring is fetched first.
        if activation, let cloud, places.library is CloudKitLibraryBackend { await cloud.fetch() }
        let before = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let settingsBefore = settings.syncedSettings()
        settingsAfterApply = nil
        changedInSync = false
        explicitInSync = false
        inSync = true
        var report: SyncReport?
        let options = options(places)
        do {
            engine.keepsAllFiles = settings.keepFiles == .all
            // The files rule: the engine works out the books it wants; the open ones go with them.
            engine.fileRule = settings.fileRule
            engine.ruleReleases = Self.ruleReleases
            engine.adoptLocalPins(keptBooks.filter { store.book($0) != nil })
            settingChangesHanded = []
            report = try await engine.sync(library: places.library, files: places.files, current: currentBooks(), options: options)
            settingsSent()
            adoptLibraryRule()
            logPlan()
            freesSpaceSafely = (places.durable?.browseSafe ?? false)
            let since = Date.now.addingTimeInterval(-Double(settings.keepDays) * 24 * 3600)
            let kept = Set(openBooks.keys).union(downloadedAt.filter { $0.value >= since }.keys)
            if settings.keepFiles == .recent {
                pruneDownloads(since: since)
                await engine.evict(keepingBooksReadSince: since, keeping: kept, library: places.library, files: places.files, options: options)
            }
            // What freeing would let go, said beside the setting.
            let preview = freesSpaceSafely ? await engine.freeSpacePreview(keepingBooksReadSince: since, keeping: kept) : nil
            freeable = preview.flatMap { $0.books > 0 ? $0 : nil }
            prefetch(places, options: options)
        } catch {
            // The engine keeps the error in `lastError`; the shelf goes on with what it has. A store out of reach is
            // waited out.
            lastPassAbsent = engine.lastError?.isExpectedAbsence ?? false
        }
        // Something changed here or came from another device: the poll keeps a quick pace for a while, and the
        // other devices hear of what went out.
        if let report, report.booksDown > 0 || report.booksUp > 0 || report.removed > 0 || report.coversDown > 0
            || report.settingsDown || report.settingsUp {
            stir()
        }
        nudge(after: report)
        coversFetchedInRun += report?.coversDown ?? 0
        if let retaken = report?.coversRetaken, !retaken.isEmpty {
            // A cover the library named was missing everywhere for a week: the book's file gave its own again.
            Self.log.notice("Covers taken again from book files: \(retaken.map(\.uuidString).joined(separator: ", "), privacy: .public)")
        }
        filesProblem = places.server?.problem
        await tidyRecentlyDeleted()
        // The sync's own changes reach `changed()` a moment later; they are let through first.
        await Task.yield()
        inSync = false
        if changedInSync, !again, userChanged(since: before, settings: settingsBefore, report: report) { schedule(explicit: explicitInSync) }
        changedInSync = false
        explicitInSync = false
        refreshMissing(force: true)
        // Another device's head changed, or files came: where books are may have changed too.
        let heard = await engine.peers()
        // The first pass read the library: what covers say of the storage is known only now. Files that went up
        // are in the storage now.
        let firstRead = !knewLibrary && engine.libraryID != nil
        let wentUp = (report?.filesUp ?? 0) + (report?.currentUp ?? 0) > 0
        if heard != peers || !(report?.requestsFulfilled.isEmpty ?? true) || (report?.booksDown ?? 0) > 0 || firstRead || wentUp {
            whereabouts = [:]
            peers = heard
            syncCount += 1
        }
        // Files asked for from another device are here: the book opens if that was asked, and a notice tells
        // of it while the app is away.
        let fulfilled = report?.requestsFulfilled ?? []
        var opening: Set<Book.ID> = []
        for id in fulfilled where openOnArrival.remove(id) != nil {
            guard let book = store.book(id), !needsFiles(book) else { continue }
            arrived = id
            opening.insert(id)
        }
        // Under the app lock the notice does not name the book, as it may show on the lock screen.
        let hidden = settings.lockEnabled
        let came = fulfilled.compactMap { id in
            store.book(id).map { (id: id, title: hidden ? String(localized: "A book arrived") : $0.title,
                                  body: String(localized: "Its files are on this device now.")) }
        }
        if !came.isEmpty { await notices.arrived(came, appActive: active, opening: opening) }
        // A book continued from another device that was not here yet, if it came soon enough.
        if let waiting = waitingActivity {
            if Date.now.timeIntervalSince(waiting.since) > Self.handoffWait {
                cancelWaitingHandoff()
            } else if store.book(waiting.activity.book) != nil {
                cancelWaitingHandoff()
                await continueReading(waiting.activity)
            }
        }
        if activation {
            activation = false
            await lookForHandoff()
        }
        // Another device took over the voice of a book read aloud here.
        let taken = await engine.voiceTakenOver()
        if !taken.isEmpty { DeviceActivity.shared.pauseVoice(in: taken) }
        // The Sync button's last word stays true: what was still going up may be in the storage now.
        if var result = lastResult, !buttonRun.isRunning {
            await fillMoving(&result)
            if result != lastResult { lastResult = result }
        }
    }

    // MARK: Reading places

    /// The reader saved its place in a book after real reading (`jump` when it got there through the contents,
    /// a search, a bookmark or the scroll bar). The place stays on this device until reading stops.
    func placeSaved(_ id: Book.ID, jump: Bool, confirmedManualRead: Bool = false) {
        // Reading on here: a Handoff still waiting for its book would only pull the reader away later.
        cancelWaitingHandoff()
        if jump {
            engine.noteJump(in: id)
            jumpedWhileOpen.insert(id)
        }
        guard isOn else { return }
        if confirmedManualRead, settings.syncPositions {
            engine.confirmManualStop(in: id)
            _ = stops.stopped(id, held: &engine.heldPlaces)
            if choice?.book == id { choice = nil }
            request()
            return
        }
        // The voice started here: its place goes out at once, so the other devices can offer "Listen here".
        if voiceToAnnounce.remove(id) != nil {
            engine.placesDue.insert(id)
            request()
        }
        // Only the place moved since the shelf was last looked at: nothing to sync for it now.
        if store.revision == seenRevision + 1 { placeOnlyRevision = store.revision }
        // A long stretch of reading without a stop publishes the place all the same, once in a while.
        // While the voice reads on, every `voicePlacePause` seconds, so "Listen here" goes on from this sentence.
        stops.voiceInterval = TimeInterval(settings.voicePlacePause)
        if stops.saved(id, at: .now, held: &engine.heldPlaces, voice: engine.aloudBooks[id] != nil) {
            // Due even if the next page turn holds the book again before a running sync is done.
            engine.placesDue.insert(id)
            request()
        }
        // Reading on here answers nothing, but the question is out of the way; it comes back with the next switch.
        if choice?.book == id { choice = nil }
    }

    // MARK: Continue from another device

    /// The book opened, the app came back to it, or it opened at a place taken from another device (`tookPlace`):
    /// a reading session carries on or begins (the reading rule).
    func readingBegan(_ id: Book.ID, tookPlace: Bool = false) {
        guard let book = store.book(id) else { return }
        Task { await engine.readingBegan(book, tookPlace: tookPlace) }
    }

    /// A place on screen while the book is read: a page turned, a scroll that settled, a place the voice reached,
    /// the target of a jump. The reading rule counts it.
    func placeShown(_ id: Book.ID, _ place: ReadingPosition, voice: Bool, image: Bool, jump: Bool) {
        guard let book = store.book(id) else { return }
        engine.readingNoted(book, at: place, voice: voice, image: image, jump: jump, spokenWord: voice && engine.aloudBooks[id] != nil)
    }

    func voiceBegan(_ id: Book.ID) {
        guard engine.aloudBooks[id] == nil else { return }
        engine.aloudBooks[id] = .now
        voiceToAnnounce.insert(id)
    }

    /// A voice stop is published even if the periodic publication just released the held place.
    func voiceStopped(_ id: Book.ID, bySleep: Bool) {
        let publish = isOn && settings.syncPositions
        engine.voiceStopped(in: id, bySleep: bySleep, publish: publish)
        voiceToAnnounce.remove(id)
        _ = stops.stopped(id, held: &engine.heldPlaces)
        guard publish else { return }
        engine.placesDue.insert(id)
        request()
    }

    /// The reader started the voice or touched a sentence while it read: the sleep-timer margin counts from here.
    func voiceTouched(_ id: Book.ID) { engine.voiceTouched(in: id) }

    /// The thresholds of the reading rule changed in Settings.
    func continueRuleChanged(_ rule: ContinueRule) { engine.continueRule = rule }

    /// The user named this device (empty: the system's name): the next head carries the name to the others.
    func renameDevice(_ name: String) {
        let kept = DeviceInfo.normalized(name)
        guard kept != engine.deviceInfo.nm else { return }
        engine.deviceInfo.nm = kept
        request()
    }

    /// This device's name as the others see it, and the system's own.
    var deviceName: (shown: String, system: String) { (engine.deviceInfo.shownName, engine.deviceInfo.name) }

    /// Looks for what to ask after switching devices: about the book open here (when one is), else about the book
    /// read here last.
    func lookForChoice() async {
        let open = openBooks.count == 1 ? openBooks.keys.first.flatMap { store.book($0) } : nil
        let found = await engine.continueChoice(for: open)
        // Only rows of books on this shelf; while books are open (two windows: no single one to ask about), only
        // rows of those books, so no other book's row lands over an open page.
        let shown = Set(openBooks.keys)
        choice = found.flatMap { found in
            var kept = found
            kept.options = found.options.filter { store.book($0.book) != nil && (shown.isEmpty || shown.contains($0.book)) }
            return kept.options.isEmpty ? nil : kept
        }
    }

    /// A row of the choice taken: the book opens there (or the reader moves there) with the paragraph lifted; a
    /// voice reading elsewhere goes on here and pauses there. No row of this choice is asked again.
    func take(_ option: ContinueOption) {
        guard let choice = offeredChoice else { return }
        // A row gone stale meanwhile (this device read further, say) can no longer be taken: the card goes rather
        // than staying with a button that does nothing.
        self.choice = nil
        guard engine.take(option, from: choice) else { return }
        switch option.kind {
        case .finished(let next):
            guard let next, store.book(next) != nil else { return }
            continuation = Continuation(book: next, position: nil)
        default:
            continuation = Continuation(book: option.book, position: option.position, listen: option.listens)
        }
    }

    /// "Stay here": none of these rows is asked again until its device reads on in a new session.
    func stayHere() {
        guard let choice = offeredChoice else { return }
        engine.answered(choice, stayed: true)
        self.choice = nil
    }

    /// "Forget" on a row: that device's place in the row's book is gone on every device. The row leaves the card;
    /// the other rows stay.
    func forget(_ option: ContinueOption) {
        if var kept = choice {
            kept.options.removeAll { $0.device == option.device && $0.book == option.book }
            choice = kept.options.isEmpty ? nil : kept
        }
        Task {
            try? await engine.forgetPlace(of: option.device, in: option.book)
            placesForgotten(in: option.book)
        }
    }

    /// "Keep only this place": every other device's place in the card's book is forgotten; this device's stays, and
    /// the card keeps only rows of other books.
    func keepOnlyThisPlace() {
        guard let book = offeredChoice?.book else { return }
        if var kept = choice {
            kept.options.removeAll { $0.book == book }
            choice = kept.options.isEmpty ? nil : kept
        }
        Task {
            try? await engine.keepOnlyThisPlace(in: book)
            placesForgotten(in: book)
        }
    }

    /// "Forget" on a device's place in the book's Details.
    func forgetPlace(of device: String, in book: Book.ID) async {
        if UITestMode.isOn { testForgottenPlaces.insert("\(device)|\(book)") }
        try? await engine.forgetPlace(of: device, in: book)
        if var kept = choice {
            kept.options.removeAll { $0.device == device && $0.book == book }
            choice = kept.options.isEmpty ? nil : kept
        }
        placesForgotten(in: book)
    }

    /// Places were forgotten here: the views that list them look again, and the forgetting goes out.
    private func placesForgotten(in book: Book.ID) {
        whereabouts[book] = nil
        syncCount += 1
        request()
    }

    /// Reading stopped in a book (the voice paused, the book closed, another one opened): its place goes out.
    func readingStopped(_ id: Book.ID) {
        engine.readingSettled(id)
        guard stops.stopped(id, held: &engine.heldPlaces) else { return }
        engine.placesDue.insert(id)
        request()
    }

    // MARK: Handoff

    /// The type of the activity of a book being read, as Info.plist lists it.
    static let readingActivityType: String = {
        let types = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String]
        return types?.first { $0.hasSuffix(".reading") } ?? "reading.book"
    }()

    /// A book to open, continued from another device.
    struct Continuation: Equatable {
        var book: Book.ID
        /// Nil: the book's own place (the next book of a series).
        var position: ReadingPosition?
        /// The voice goes on here from that place ("Listen here").
        var listen = false
    }

    /// What the activity of the book open here carries: the book and the place on screen, tagged as a jump when
    /// the reader got there by a jump (contents, search, bookmark, scroll bar, a place continued from elsewhere)
    /// since the book was opened, so a deliberate move back wins on the continuing device.
    func activityInfo(for id: Book.ID, at position: ReadingPosition) -> (title: String, info: [String: Any])? {
        guard let book = store.book(id),
              let activity = engine.readingActivity(for: book, at: position, jump: jumpedWhileOpen.contains(id)) else { return nil }
        return (book.title, activity.userInfo)
    }

    /// Another device handed over the book it shows: it opens here at that place, or at this device's own place
    /// when that wins by the forward rule. A book not here yet opens after the next sync brings it.
    func continueReading(_ activity: NSUserActivity) {
        guard let reading = ReadingActivity(userInfo: activity.userInfo) else { return }
        let title = activity.title
        Task { await continueReading(reading, title: title) }
    }

    /// The Handoff that waits for its book is given up.
    func cancelWaitingHandoff() {
        waitingActivity = nil
        waitingForHandoff = nil
    }

    private func continueReading(_ activity: ReadingActivity, title: String? = nil) async {
        guard let chosen = await engine.continuing(activity) else {
            if store.book(activity.book) == nil {
                waitingActivity = (activity, .now)
                waitingForHandoff = title ?? ""
                request()
            }
            return
        }
        cancelWaitingHandoff()
        // The book is open here at the place that stays: nothing to do.
        guard let book = store.book(chosen.book) else { return }
        if openBooks[book.id] != nil, !chosen.jump, book.position == chosen.position { return }
        if book.position != chosen.position {
            guard engine.acceptContinuation(chosen.position, in: book, from: activity.place.lr) else { return }
        }
        if needsFiles(book), !isRequested(book.id) {
            try? await engine.request(book)
        }
        if chosen.jump {
            engine.noteJump(in: chosen.book)
            jumpedWhileOpen.insert(chosen.book)
        }
        // The user chose this place on the other device (system Handoff): the question about it is answered.
        choice = nil
        continuation = Continuation(book: chosen.book, position: chosen.position)
    }

    /// The place a book opens at by the forward rule, with the device that left it.
    func currentPlace(of book: Book) async -> DevicePlace? { await engine.currentPlace(of: book) }

    /// Device positions used by the continuation prompt.
    func places(of book: Book) async -> [DevicePlace] {
        // "-uiTestPlaces": three devices' places in every book (nothing syncs in a test run), less those forgotten.
        if UITestMode.isOn, CommandLine.arguments.contains("-uiTestPlaces") {
            var place = ReadingPosition(chapter: 2, block: 3, fractionInChapter: 0.2, chapterTitle: "III", snippet: "")
            place.bookFraction = 0.03
            var further = place
            further.chapter = 5
            further.chapterTitle = "VI"
            further.bookFraction = 0.12
            return [
                DevicePlace(device: "h000000001", name: deviceName.shown, isThisDevice: true, position: place, fraction: 0.03,
                            at: .now - 120, move: .read, isCurrent: true, kind: engine.deviceInfo.kind),
                DevicePlace(device: "m000000001", name: "Stand Mac", isThisDevice: false, position: further, fraction: 0.12,
                            at: .now - 600, move: .read, isCurrent: true, kind: "mac"),
                DevicePlace(device: "p000000001", name: "Test iPad", isThisDevice: false, position: place, fraction: 0.03,
                            at: .now - 86_400, move: .read, isCurrent: true, kind: "ipad"),
            ].filter { !testForgottenPlaces.contains("\($0.device)|\(book.id)") }
        }
        return await engine.places(of: book)
    }
    /// Places forgotten in a test run, where nothing syncs.
    @ObservationIgnored private var testForgottenPlaces: Set<String> = []

    /// Progress through a book: the furthest place any device reached, or this device's place when that is
    /// further (not published yet). An accidental return to the start never lowers it.
    func progress(of book: Book) -> Double {
        if book.status == .finished { return 1 }
        #if DEBUG
        // "-uiTestFurthest": another device read 5% further than the place here, as after going back.
        if UITestMode.isOn, CommandLine.arguments.contains("-uiTestFurthest") { return min(1, book.progress + 0.05) }
        #endif
        return max(book.progress, engine.furthest[book.id] ?? 0)
    }

    /// Once the app is active and has pulled: the choice after switching devices, if there is one.
    private func lookForHandoff() async {
        await lookForChoice()
    }

    /// Whether a change seen during a sync was more than what the sync itself put on the shelf. A sync writes
    /// the books it took from other devices, so more books changed than it took means the user changed some;
    /// a change to the same book as the sync waits for the next one, which finds it all the same.
    private func userChanged(since before: [Book.ID: Book], settings settingsBefore: SyncedSettings?, report: SyncReport?) -> Bool {
        guard let report else { return true }
        let now = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = Set(before.keys).union(now.keys).filter { before[$0] != now[$0] }.count
        if changed > report.booksDown + report.removed { return true }
        return settings.syncedSettings() != (settingsAfterApply ?? settingsBefore)
    }

    /// The books open here: the engine adds the books the files rule wants (`SyncEngine.fileRule`) and the pins.
    private func currentBooks() -> Set<Book.ID> {
        Set(openBooks.keys)
    }

    /// Books the reader asked to have in storage for every device ("Upload to iCloud" on the shelf), whatever their
    /// status, as this device knew them before pins were synced; once they are (`SyncEngine.pinsSynced`), the synced
    /// pins are written here too, so an earlier build on this device keeps them.
    @ObservationIgnored private var keptBooks: Set<Book.ID> =
        Set((SyncCenter.defaults.stringArray(forKey: "sync.keptBooks") ?? []).compactMap(UUID.init(uuidString:)))

    private func saveKeptBooks() {
        Self.defaults.set(keptBooks.map(\.uuidString).sorted(), forKey: "sync.keptBooks")
    }

    /// Puts these books' files in storage for every device ("Keep in storage"), with a sync that starts now.
    func keepInLibrary(_ ids: Set<Book.ID>) {
        keptBooks.formUnion(ids)
        saveKeptBooks()
        engine.setPins(ids, on: true)
        request()
    }

    /// No longer keeps these books in storage for every device; the rule decides again.
    func stopKeeping(_ ids: Set<Book.ID>) {
        keptBooks.subtract(ids)
        saveKeptBooks()
        engine.setPins(ids, on: false)
        request()
    }

    /// The books kept in storage for every device, on the shelf.
    var keptInStorage: [Book] {
        let ids = engine.pinsSynced ? engine.pins : engine.pins.union(keptBooks)
        return store.books.filter { ids.contains($0.id) }
    }

    /// The books whose files are only on this device, for Settings › Devices: with sync off every book with its
    /// files here; with sync on as the last sync found them; nil before this device's first sync read the library.
    var onlyOnThisDevice: FilePlan.Item? {
        guard isOn else {
            let here = store.books.filter { !$0.files.isEmpty && $0.files.allSatisfy(store.hasLocalFile) }
            return FilePlan.Item(books: here.count, bytes: here.reduce(Int64(0)) { $0 + $1.files.reduce(Int64(0)) { $0 + Int64($1.byteCount) } })
        }
        return engine.libraryID == nil ? nil : engine.onlyHere
    }

    /// The reader changed the files rule here: it goes over the library's at the next sync, even after a quit.
    func fileRuleChanged() {
        engine.fileRule = settings.fileRule
        engine.fileRuleEdited = true
        Self.defaults.set(true, forKey: Self.ruleEditedKey)
        syncNow()
    }

    /// Whether this build lets the files rule free copies in storage, or only works out what
    /// it would free (the dry run, shown in Settings and logged on every sync). One value for the whole app:
    /// `JRLRuleReleases` in Info.plist, off in this build; the build that turns real releases on sets it there.
    static let ruleReleases: Bool = Bundle.main.object(forInfoDictionaryKey: "JRLRuleReleases") as? Bool ?? false

    /// A change of the files rule made here that has not gone to the library yet.
    private static let ruleEditedKey = "sync.files.ruleEdited"
    /// The library's rule as this device last took or wrote it (`SyncEngine.knownRule`).
    private static let knownRuleKey = "sync.files.knownRule"

    private static var knownRule: FileRule? {
        get { defaults.data(forKey: knownRuleKey).flatMap { try? JSONDecoder().decode(FileRule.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: knownRuleKey) }
    }

    /// Another device keeping its files in the same store chose another rule: asked once on the shelf.
    private(set) var ruleQuestion: RuleQuestion?

    /// The reader's answer to `ruleQuestion`: the other device's "which" and days from now on here, or this
    /// device's own, which then goes to the library for every device.
    func answerRuleQuestion(takeTheirs: Bool) {
        guard let question = ruleQuestion else { return }
        ruleQuestion = nil
        if engine.ruleQuestion != nil {
            engine.answerRuleQuestion(takeTheirs: takeTheirs)
        } else if takeTheirs {
            engine.knownRule = question.theirs
        }
        if takeTheirs {
            Self.knownRule = question.theirs
            settings.setFilesWhich(question.theirs.which)
            settings.setFilesFreeAfter(question.theirs.freeAfter)
            engine.fileRule = settings.fileRule
            syncNow()
        } else {
            fileRuleChanged()
        }
    }

    /// Takes the library's rule ("which" and days; the place stays this device's own) and its pins, once every
    /// device reads them.
    private func adoptLibraryRule() {
        // A rule of this device's own that differs from another device's for the same store is asked about;
        // a rule chosen for another store is not taken.
        #if DEBUG
        let staged = UITestMode.isOn && ruleQuestion != nil
        #else
        let staged = false
        #endif
        if !staged, engine.ruleQuestion != ruleQuestion { ruleQuestion = engine.ruleQuestion }
        if let rule = engine.syncedRule, ruleQuestion == nil, !engine.fileRuleEdited, let own = engine.fileRule, rule.samePlace(as: own) {
            if rule.which != settings.filesWhich { settings.setFilesWhich(rule.which) }
            if rule.freeAfter != settings.filesFreeAfter { settings.setFilesFreeAfter(rule.freeAfter) }
        }
        if !engine.fileRuleEdited { Self.defaults.removeObject(forKey: Self.ruleEditedKey) }
        if engine.knownRule != Self.knownRule { Self.knownRule = engine.knownRule }
        if engine.pinsSynced, engine.pins != keptBooks {
            keptBooks = engine.pins
            saveKeptBooks()
        }
    }

    /// What the files rule does now, in the log after every sync: a dry run while real releases are off.
    private func logPlan() {
        guard let plan = engine.filePlan else { return }
        let mode = plan.live ? "live" : plan.dryRun ? "dry run" : "waiting for every device"
        Self.log.info("""
            Files rule (\(mode, privacy: .public)): upload \(plan.upload.books) (\(plan.upload.bytes) B), \
            free \(plan.free.books) (\(plan.free.bytes) B), \(plan.freeNow.count) past the grace, \
            only copy \(plan.onlyCopy.books), pinned \(plan.pinned)
            """)
    }

    /// Whether the book is kept in storage for every device ("Keep in Storage").
    func isKept(_ id: Book.ID) -> Bool {
        (engine.pinsSynced ? engine.pins : engine.pins.union(keptBooks)).contains(id)
    }

    private func options(_ places: Places) -> SyncOptions {
        SyncOptions(files: true, positions: settings.syncPositions, statuses: settings.syncStatuses,
                    // The Recently Deleted time is the library's, not a group of settings: once changed here it goes
                    // out even when no group is synced, or the library would end removed books sooner than chosen.
                    settings: settings.syncSettings || settings.syncVoices || settings.syncStatuses
                        || settings.trashRetention.since != nil || settings.continueRule.since != nil,
                    stats: Features.shared.isOn(.statistics) && settings.keepStats,
                    settingsProvider: { [weak self] in self?.settingsForSync() },
                    settingsApplier: { [weak self] data in self?.takeLibrarySettings(data) },
                    settingChanges: { [weak self] in
                        guard let self else { return SettingChanges(groups: []) }
                        let groups = localSettings().flatMap { try? JSONValue(parsing: $0) }?.object.map { Set($0.keys) } ?? []
                        return SettingChanges(paths: settingChanges.paths, groups: groups)
                    },
                    // Read without handing the sync the reader's changes (`settingsForSync`): one made while it runs
                    // stays to be sent.
                    heldSettings: { [weak self] in self?.settingsToSend() },
                    // Once recorded, the reader's changes go out even if the sync throws later (the app leaves the
                    // front, a transfer fails): they are not told again as changes over another device's newer ones.
                    settingsRecorded: { [weak self] in self?.settingsSent() },
                    filesPlace: places.place, filesSummary: places.summary)
            .with(coverBackfill: networkIsCheap)
            .with(lowData: networkIsConstrained)
    }

    /// Follows what the network costs; a network that became cheap starts a sync, so the covers that waited go.
    /// Also follows whether there is a network at all: without one, a server or CloudKit is not tried; when it
    /// comes back, one try goes after a short random wait, so devices on one network do not all go at once.
    private func watchNetworkCost() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let cheap = up && !path.isConstrained && !path.isExpensive
            let constrained = path.isConstrained
            let expensive = path.isExpensive
            Task { @MainActor [weak self] in
                guard let self else { return }
                networkIsConstrained = constrained
                // A book another device asks for waits for Wi-Fi or for Low Data Mode to end, unless sent by hand.
                engine.networkHold = constrained ? .lowdata : expensive ? .wifi : nil
                let back = reach.network(up: up)
                if back { reconnected() }
                guard cheap != networkIsCheap else { return }
                networkIsCheap = cheap
                if !cheap { stopPrefetch() }
                if cheap, !back { request() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "sync.network-cost", qos: .utility))
    }

    /// The network came back: the backoff is over, and one try goes soon.
    private func reconnected() {
        retryTask?.cancel()
        let delay = cadence.reconnectDelay(unit: Double.random(in: 0..<1))
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            retryTask = nil
            stir()
            request(.told)
        }
    }

    /// The synced settings to send: this device's groups over the last ones taken from the sync folder, so the
    /// groups other devices sync and this one does not are kept, and a device that syncs fewer groups does not
    /// look changed after every sync. Settings a newer build added, which this one cannot hold, go back as
    /// they came.
    private func settingsToSend() -> Data? {
        guard let local = settings.syncedSettings().flatMap(SyncedSettings.encode) else { return nil }
        let base = settingsBase
        let held = base.flatMap { try? JSONDecoder().decode(SyncedSettings.self, from: $0) }.flatMap(SyncedSettings.encode)
        return SyncEngine.settingsToSend(local: local, base: base, held: held)
    }

    /// "Delete all settings": every setting here back to its default. With `everywhere`, the synced settings are
    /// sent as new edits, so every device takes the defaults; without it, the sync takes the defaults as what it
    /// already sent, and the other devices keep theirs.
    func resetSettings(everywhere: Bool) async {
        // The engine's memory of the settings is changed between syncs only.
        while engine.syncing { try? await Task.sleep(for: .milliseconds(200)) }
        noteSettingChanges()
        settings.resetToDefaults()
        PageDefaults.shared.reset()
        KeySettings.shared.reset()
        // On every device: each setting is the reader's change. Here only: nothing the reader changed before goes out.
        if everywhere {
            settingChanges.noteAll(localSettings())
        } else {
            settingChanges.forget()
            settingChanges.take(localSettings())
        }
        settingGroupsSeen = syncedGroups()
        saveSettingChanges()
        engine.adoptSettings(settingsToSend(), everywhere: everywhere)
        settingsAfterApply = settings.syncedSettings()
        if everywhere, isOn { schedule() }
    }

    /// How "Import from a folder" takes the settings of a copy of the sync folder: as a sync takes another device's,
    /// but as the reader's choice. The settings it brings are noted as changed by the reader (`settingChanges`), so
    /// the next sync sends them to the other devices.
    func folderImportOptions(takeSettings: Bool) -> FolderImportOptions {
        FolderImportOptions(settings: takeSettings,
                            settingsProvider: { [weak self] in self?.settingsToSend() },
                            settingsApplier: { [weak self] data in
                                guard let self, let value = try? JSONDecoder().decode(SyncedSettings.self, from: data) else { return }
                                settings.apply(value)
                            })
    }

    // MARK: The reader's changes of the synced settings

    private static let settingChangesKey = "sync.settingChanges"
    private static let settingGroupsSeenKey = "sync.settingGroupsSeen"
    /// Synced settings the app works out for this device's screen, for older builds only: never the reader's change.
    private static let workedOutSettings = ["reader.margins", "reader.twoPages"]

    /// This device's synced settings as they are now, without those of other devices passed on for them.
    private func localSettings() -> Data? {
        settings.syncedSettings().flatMap(SyncedSettings.encode)
    }

    /// The groups of settings the reader switched on for the sync here (`AppSettings.syncedSettings`).
    private func syncedGroups() -> Set<String> {
        var groups: Set<String> = []
        if settings.syncSettings { groups.formUnion(["reader", "pages", "keys"]) }
        if settings.syncVoices { groups.insert("speech") }
        if settings.syncStatuses, settings.rememberFilters { groups.insert("shelf") }
        return groups
    }

    /// At launch: the settings as they are are no change of the reader's (what the launch or an update worked out). A
    /// group switched on since this build last looked (under an older build, which keeps no log) is noted as switched on.
    private func startSettingChanges() {
        let groups = syncedGroups()
        let before = settingChanges.paths
        settingChanges.launch(localSettings(), groups: groups,
                              lastSeen: Self.defaults.stringArray(forKey: Self.settingGroupsSeenKey).map(Set.init))
        if settingChanges.paths != before { saveSettingChanges() }
        settingGroupsSeen = groups
        // Written also when unchanged: the first launch of this build keeps what it saw.
        Self.defaults.set(groups.sorted(), forKey: Self.settingGroupsSeenKey)
        settings.appChanges = { [weak self] change in
            guard let self else { return change() }
            changeSettingsUnnoted(change)
        }
        observeSettingChanges()
        // Quitting: what the reader changed last is noted before the app is gone (leaving the front notes it too).
        #if os(iOS) || os(visionOS) || os(tvOS)
        let terminating = UIApplication.willTerminateNotification
        #elseif os(macOS)
        let terminating = NSApplication.willTerminateNotification
        #endif
        stopObservers.append(NotificationCenter.default.addObserver(forName: terminating, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteSettingChanges() }
        })
    }

    /// Follows the synced settings. A change is noted at once (and the noted settings saved), so the app killed right
    /// after it loses nothing; further changes within the next second are noted at its end, so a slider dragged is
    /// looked at twice. What is not noted yet is noted before a sync reads or takes the settings, and when the app
    /// or a scene leaves the front or the app quits.
    private func observeSettingChanges() {
        withObservationTracking {
            settings.trackSyncedFields()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                observeSettingChanges()
                guard settingChangeNote == nil else { return }
                noteSettingChanges()
                settingChangeNote = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.noteSettingChanges()
                }
            }
        }
    }

    /// Notes what the reader changed of the synced settings since they were last looked at. A group switched on or
    /// off is no change of the reader's: its settings are the library's once it is synced.
    private func noteSettingChanges() {
        settingChangeNote?.cancel()
        settingChangeNote = nil
        let groups = syncedGroups()
        let switched = groups.symmetricDifference(settingGroupsSeen)
        settingGroupsSeen = groups
        let before = settingChanges.paths
        settingChangesSinceRead.formUnion(settingChanges.note(localSettings(), quiet: switched))
        if settingChanges.paths != before { saveSettingChanges() }
    }

    /// A change of the synced settings that is not the reader's (taken from the library, worked out by the app):
    /// what the reader changed before is noted first.
    private func changeSettingsUnnoted(_ change: () -> Void) {
        noteSettingChanges()
        change()
        settingChanges.take(localSettings())
        settingGroupsSeen = syncedGroups()
    }

    /// The settings a sync sends, with the reader's changes noted so far handed to it.
    private func settingsForSync() -> Data? {
        noteSettingChanges()
        settingChangesHanded.formUnion(settingChanges.paths)
        settingChangesSinceRead = []
        return settingsToSend()
    }

    /// Takes the library's settings a sync gives, as no change of the reader's. The reader's changes made while the
    /// sync ran, which it did not send, stay: the next sync sends them.
    private func takeLibrarySettings(_ data: Data) {
        noteSettingChanges()
        let kept = SettingChangeLog.keeping(settingChangesSinceRead, of: localSettings(), in: data)
        guard let taken = try? JSONDecoder().decode(SyncedSettings.self, from: data) else { return }
        // The engine remembers these settings as taken, so they are taken: as they came, should the reader's changes
        // kept over them not make settings this build can read.
        let value = (try? JSONDecoder().decode(SyncedSettings.self, from: kept)) ?? taken
        settingsBase = data
        changeSettingsUnnoted { settings.apply(value) }
        // A change kept against the library is a change still to send: the sync goes again for it.
        settingsAfterApply = settingChangesSinceRead.isEmpty ? settings.syncedSettings() : nil
    }

    /// Once a sync recorded the settings, and after it: the reader's changes it was handed went out, but for those
    /// changed again since.
    private func settingsSent() {
        let sent = settingChangesHanded.subtracting(settingChangesSinceRead)
        settingChangesHanded = []
        guard !sent.isDisjoint(with: settingChanges.paths) else { return }
        settingChanges.sent(sent)
        saveSettingChanges()
    }

    private func saveSettingChanges() {
        Self.defaults.set(settingChanges.paths.sorted(), forKey: Self.settingChangesKey)
    }

    /// The settings last taken from the sync folder, as they came, kept across launches.
    private var settingsBase: Data? {
        get { Self.defaults.data(forKey: "sync.settingsBase") }
        set { Self.defaults.set(newValue, forKey: "sync.settingsBase") }
    }

    /// Watches the shelf and the synced settings; a change is sent 10 seconds after it, or within a minute
    /// while changes keep coming (pages turned while reading); an explicit single action after 2 seconds (`SendDelay`).
    private func observe() {
        withObservationTracking {
            _ = store.books
            settings.trackSyncedFields()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.changed()
                self?.observe()
            }
        }
    }

    private func changed() {
        refreshMissing(force: false)
        let revision = store.revision
        defer { seenRevision = revision }
        guard isOn else { return }
        // A page turned in a book being read: kept here until reading stops.
        if revision == placeOnlyRevision { return }
        // What a sync puts on the shelf is not a change to send back; whether the user changed something too is
        // told once the sync ends.
        let explicit = store.explicitRevision == revision
        if inSync || engine.syncing {
            changedInSync = true
            if explicit { explicitInSync = true }
            return
        }
        schedule(explicit: explicit)
    }

    private func schedule(explicit: Bool = false) {
        let now = Date.now
        let first = firstChange ?? now
        firstChange = first
        if explicit, firstExplicit == nil { firstExplicit = now }
        let wait = SendDelay.standard.wait(since: first, firstExplicit: firstExplicit, now: now)
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            pending = nil
            firstChange = nil
            firstExplicit = nil
            request()
        }
    }

    // MARK: Backend

    /// Where this sync goes: the library's backend and the book files' one.
    struct Places {
        var library: any SyncBackend
        /// The library itself, the server that keeps the book files apart, or nil for only on the devices.
        var files: (any SyncBackend)?
        var place: FilesPlace
        var summary: String?
        /// The book files' own server, when they are kept apart.
        var server: FilesServer?

        /// Where every book file is kept for good; nil when they stay on the devices.
        var durable: (any SyncBackend)? { place == .library ? library : server }
    }

    /// The backends for the current setup, or nil with `setupProblem` saying why the library can't be synced.
    func places() async -> Places? {
        setupProblem = nil
        guard let library = await libraryBackend() else { return nil }
        if debugRoot != nil {
            if debugFilesOnDevices { return Places(library: library, files: nil, place: .devices) }
            if let debugFiles {
                let summary = "debug/" + debugFiles.lastPathComponent
                // It stands in for an SMB share, which a reader cannot empty by browsing the app's files.
                let server = FilesServer(FolderBackend(root: debugFiles, browseSafe: true), summary: summary, problem: nil,
                                         unreachable: String(localized: "The folder with the book files can't be reached."))
                return Places(library: library, files: server, place: .smb, summary: summary, server: server)
            }
            return Places(library: library, files: library, place: .library)
        }
        switch settings.filesPlace {
        case .library:
            return Places(library: library, files: library, place: .library)
        case .devices:
            return Places(library: library, files: nil, place: .devices)
        case .smb:
            let found = await smbBackend()
            let summary = smbSummary
            let server = FilesServer(found.backend, summary: summary, problem: found.problem,
                                     unreachable: String(localized: "The SMB server with the book files can't be reached. Check that it's on and connected."))
            return Places(library: library, files: server, place: .smb, summary: summary, server: server)
        case .webDAV:
            let backend = webDAVBackend()
            let server = FilesServer(backend, summary: backend?.summary ?? "",
                                     problem: String(localized: "Enter the address of the WebDAV server for the book files."),
                                     unreachable: String(localized: "The WebDAV server with the book files can't be reached. Check the address and the connection."))
            return Places(library: library, files: server, place: .webdav, summary: backend?.summary, server: server)
        }
    }

    /// The library's backend, or nil with `setupProblem` saying why.
    private func libraryBackend() async -> (any SyncBackend)? {
        if let debugRoot { return FolderBackend(root: debugRoot) }
        // A test stand syncs the library and every book file with the test WebDAV server, and nowhere else.
        if StandMode.isOn, settings.librarySync != .webDAV || settings.filesPlace != .library {
            setupProblem = "This test stand syncs only with its test WebDAV server."
            return nil
        }
        if settings.librarySync != .iCloud || settings.iCloudPlace != .container { dropWatch() }
        cloudOnly = false
        if settings.librarySync != .iCloud {
            // The library left iCloud: CloudKit keeps what it queued, but is neither polled nor sent to.
            cloudAvailable = false
            cloudKit = nil
        }
        switch settings.librarySync {
        case .off:
            return nil
        case .smb:
            let found = await smbBackend()
            if found.backend == nil { setupProblem = found.problem }
            return found.backend
        case .iCloud where settings.iCloudPlace == .container:
            closePicked()
            await startCloudKit()
            var url = container
            if url == nil { url = await lookUpICloud() }
            guard let url else {
                // iCloud Drive is off for the app, but CloudKit can hold the library alone.
                if let alone = withCloudKit(nil) {
                    cloudOnly = true
                    return alone
                }
                setupProblem = iCloudProblem ?? String(localized: "iCloud can't be reached.")
                return nil
            }
            // iCloud tells of another device's change here, so nothing needs to be polled.
            return withCloudKit(FolderBackend(root: url, changeWatch: changeWatch(for: url)))
        case .iCloud:
            guard let url = openFolder() else {
                setupProblem = settings.syncFolderName.isEmpty ? String(localized: "Choose a folder to sync with.")
                                                               : String(localized: "Access to the sync folder was lost. Choose it again.")
                return nil
            }
            await startCloudKit()
            return withCloudKit(FolderBackend(root: url))
        case .webDAV:
            guard let backend = webDAVBackend() else {
                setupProblem = String(localized: "Enter the server address.")
                return nil
            }
            return backend
        }
    }

    private func webDAVBackend() -> WebDAVBackend? {
        guard let base = Self.address(settings.webDAVAddress) else { return nil }
        return WebDAVBackend(base: base, folder: Self.webDAVFolder(settings.webDAVFolder), user: Self.webDAVUser(settings.webDAVUser),
                             password: StandMode.webDAV?.password ?? KeyStore.get(Self.passwordAccount) ?? "")
    }

    /// The SMB folder for people to read and for other devices to compare: the server, share and folder, such as
    /// "nas.local/books/Just Read". No user name.
    private var smbSummary: String {
        var server = ""
        if case .success(let address) = Self.checkSMB(settings.smbAddress), let host = address.host() {
            server = ([host] + address.pathComponents.dropFirst()).joined(separator: "/")
        }
        let folder = settings.smbFolderName
        if server.isEmpty { return folder }
        if folder.isEmpty || server.hasSuffix("/" + folder) { return server }
        return server + "/" + folder
    }

    /// Where the library says the book files are, when that is a server this device isn't set up for.
    var filesElsewhere: FilesLocation? {
        guard isOn, debugRoot == nil, let recorded = engine.filesLocation else { return nil }
        let here: FilesPlace? = switch settings.filesPlace {
        case .library: .library
        case .devices: .devices
        case .smb: .smb
        case .webDAV: .webdav
        }
        switch recorded.place {
        case .smb, .webdav: return recorded.place == here ? nil : recorded
        case .library, .devices: return nil
        }
    }

    /// A typed address as a URL; "https://" is assumed when no scheme is given.
    static func address(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let full = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host() != nil else { return nil }
        return url
    }

    /// The WebDAV folder as the backend takes it: no spaces or slashes around it.
    static func webDAVFolder(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
    }

    static func webDAVUser(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A WebDAV server, folder and user told apart from how they were typed: spaces, slashes at the ends and the
    /// case of the scheme and server name do not make another place.
    static func webDAVTarget(address: String, folder: String, user: String) -> String {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = Self.address(address), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
            while parts.path.hasSuffix("/") { parts.path.removeLast() }
            base = parts.string ?? base
        }
        return "webdav|\(base)|\(webDAVFolder(folder))|\(webDAVUser(user))"
    }

    /// A target saved before targets were normalised, normalised the same way, so updating does not reset the sync.
    private static func normalized(_ target: String) -> String {
        let parts = target.components(separatedBy: "|")
        guard parts.count == 4, parts[0] == "webdav" else { return target }
        return webDAVTarget(address: parts[1], folder: parts[2], user: parts[3])
    }

    /// What the sync talks to; when it changes, what was known of the old place is forgotten.
    /// Only the library's place counts: the book files moving elsewhere is noted by the engine itself.
    private func noteTarget() {
        let target: String
        if let debugRoot {
            target = "debug|" + debugRoot.path
        } else {
            switch settings.librarySync {
            case .off: return
            case .iCloud where settings.iCloudPlace == .container: target = "icloud|container"
            case .iCloud: target = "folder|" + (picked?.url.standardizedFileURL.path ?? "")
            case .smb: target = "smb|" + (share?.place ?? "")
            case .webDAV: target = Self.webDAVTarget(address: settings.webDAVAddress, folder: settings.webDAVFolder, user: settings.webDAVUser)
            }
        }
        let defaults = Self.defaults
        let saved = defaults.string(forKey: "sync.target")
        if saved != target {
            if let saved, Self.normalized(saved) == target {
                defaults.set(target, forKey: "sync.target")
                return
            }
            if saved != nil {
                engine.reset()
                // The old library's rule as last taken, and a question about it, never stand for the new library.
                Self.knownRule = nil
                ruleQuestion = nil
            }
            whereabouts = [:]
            settingsBase = nil
            defaults.set(target, forKey: "sync.target")
        }
    }

    // MARK: A new place for the library

    /// The library picker in Settings, Sync. iCloud, Off and the place in use take effect at once. An SMB share
    /// or a WebDAV server is moved to only once it is filled in and answers; until then the library keeps
    /// syncing where it did, so a choice left half done never stops the sync.
    func chooseLibrary(_ library: LibrarySync) {
        guard library == .smb || library == .webDAV, library != settings.librarySync else {
            pendingLibrary = nil
            if settings.librarySync != library { settings.librarySync = library }
            return
        }
        pendingLibrary = library
        Task { await checkPendingLibrary() }
    }

    /// Moves the library to the place being set up when that place answers now.
    func checkPendingLibrary() async {
        guard let library = pendingLibrary else { return }
        let reached = switch library {
        case .smb: await smbFolderOpens()
        case .webDAV: await webDAVAnswers()
        case .iCloud, .off: true
        }
        if reached { libraryReached(library) }
    }

    /// The place being set up answered (its folder was chosen, it connected, or its test passed): the library
    /// moves there and syncs.
    func libraryReached(_ library: LibrarySync) {
        guard pendingLibrary == library else { return }
        pendingLibrary = nil
        settings.librarySync = library
        request()
    }

    /// Whether the folder chosen on the SMB share opens now. Nothing is kept open.
    private func smbFolderOpens() async -> Bool {
        if let share {
            let open = share.url
            return await Task.detached(priority: .utility, operation: { Self.isFolder(open) }).value
        }
        guard !settings.smbFolderName.isEmpty, let saved = try? Data(contentsOf: bookmarkURL(for: .smb)) else { return false }
        guard let found = await Task.detached(priority: .utility, operation: { Self.resolveShared(saved) }).value else { return false }
        if found.scoped { found.url.stopAccessingSecurityScopedResource() }
        return true
    }

    /// Whether the WebDAV server as set up answers with its folder.
    private func webDAVAnswers() async -> Bool {
        guard let backend = webDAVBackend() else { return false }
        return (try? await backend.testConnection()) != nil
    }

    /// Tests a WebDAV setup before it is used: how many books its folder holds.
    func testConnection(address: String, folder: String, user: String, password: String) async throws -> Int {
        guard let base = Self.address(address) else { throw SyncError.other(String(localized: "Enter the server address.")) }
        let backend = WebDAVBackend(base: base, folder: Self.webDAVFolder(folder), user: Self.webDAVUser(user), password: password)
        return try await backend.testConnection()
    }

    /// What a WebDAV folder holds, read only, for the question before it is used (another library's book files, or a
    /// library of the older format); nil when it cannot be read.
    func inspectWebDAV(address: String, folder: String, user: String, password: String) async -> PickedFolderContents? {
        guard let base = Self.address(address) else { return nil }
        let backend = WebDAVBackend(base: base, folder: Self.webDAVFolder(folder), user: Self.webDAVUser(user), password: password)
        return try? await PickedFolder.inspect(backend, library: engine.libraryID)
    }

    /// What a picked folder holds, read only; nil when it cannot be read.
    static func inspect(_ picked: URL, library: UUID?) async -> PickedFolderContents? {
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        return try? await PickedFolder.inspect(FolderBackend(root: picked, sweepsUploadParts: false), library: library)
    }

    // MARK: Folder

    /// The folders a picker chooses: one for the library instead of the app's own iCloud folder, one on the SMB share.
    enum PickedFor {
        case iCloud, smb
    }

    private struct OpenFolder {
        var url: URL
        var scoped: Bool
        /// The folder told apart from where it happens to be mounted, for `noteTarget`.
        var place: String
    }

    private var bookmarkURL: URL { bookmarkURL(for: .iCloud) }

    /// The iCloud folder and the SMB folder have bookmarks of their own, so switching between them loses neither.
    private func bookmarkURL(for purpose: PickedFor) -> URL {
        support.appendingPathComponent(purpose == .smb ? "smb.bookmark" : "folder.bookmark")
    }

    /// Takes the folder chosen in the picker, for the library instead of the app's iCloud folder, or on the SMB
    /// share. `makingSubfolder` makes "Just Read" inside it and uses that.
    func choose(_ chosen: URL, makingSubfolder: Bool, for purpose: PickedFor = .iCloud) throws {
        let access = chosen.startAccessingSecurityScopedResource()
        defer { if access { chosen.stopAccessingSecurityScopedResource() } }
        var url = chosen
        if makingSubfolder {
            url = chosen.appendingPathComponent(Self.suggestedName, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let bookmark = try SecurityBookmark.data(for: url, readOnly: false)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try bookmark.write(to: bookmarkURL(for: purpose), options: .atomic)
        if purpose == .smb {
            closeShare()
            settings.smbFolderName = url.lastPathComponent
            if settings.smbAddress.isEmpty, let address = Self.serverAddress(of: url) { settings.smbAddress = address }
            serverNotConnected = false
            triedConnecting = false
            // A folder just chosen on the share is there: a library waiting for it moves there now.
            if pendingLibrary == .smb || !settings.usesSMB {
                pendingLibrary = nil
                settings.librarySync = .smb
            }
        } else {
            pendingLibrary = nil
            closePicked()
            settings.syncFolderName = url.lastPathComponent
            settings.iCloudPlace = .folder
            settings.librarySync = .iCloud
        }
        request()
    }

    static let suggestedName = "Just Read"

    /// True for a folder that holds other things and no library: better to sync in a folder of its own.
    static func looksForeign(_ picked: URL) -> Bool {
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        guard picked.lastPathComponent != suggestedName,
              let names = try? FileManager.default.contentsOfDirectory(atPath: picked.path) else { return false }
        let visible = names.filter { !$0.hasPrefix(".") }
        return !visible.isEmpty && !visible.contains("library.json")
    }

    /// The folder chosen for the library with its access started, or nil when it cannot be opened.
    private func openFolder() -> URL? {
        if let picked { return picked.url }
        guard let saved = try? Data(contentsOf: bookmarkURL) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: saved, options: SecurityBookmark.resolveOptions(mounting: false), relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        let access = url.startAccessingSecurityScopedResource()
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            if access { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        // A moved or renamed folder gets a fresh bookmark while it is open.
        if stale, let fresh = try? SecurityBookmark.data(for: url, readOnly: false) { try? fresh.write(to: bookmarkURL, options: .atomic) }
        picked = OpenFolder(url: url, scoped: access, place: url.standardizedFileURL.path)
        if settings.syncFolderName != url.lastPathComponent { settings.syncFolderName = url.lastPathComponent }
        return url
    }

    private func closePicked() {
        if let picked, picked.scoped { picked.url.stopAccessingSecurityScopedResource() }
        picked = nil
    }

    private func closeShare() {
        if let share, share.scoped { share.url.stopAccessingSecurityScopedResource() }
        share = nil
    }

    // MARK: SMB

    /// A FolderBackend over the folder chosen on the SMB share, for the library or the book files. A share that is
    /// not mounted is connected to once on the Mac; otherwise `problem` says what to do.
    private func smbBackend() async -> (backend: FolderBackend?, problem: String?) {
        // A share on a server: nothing the user browses as their own files (BrowseSafe).
        if let url = await openSMBFolder() { return (FolderBackend(root: url, browseSafe: true), nil) }
        guard !settings.smbFolderName.isEmpty, FileManager.default.fileExists(atPath: bookmarkURL(for: .smb).path) else {
            return (nil, String(localized: "Choose a folder on the server."))
        }
        #if os(macOS)
        if !triedConnecting, case .success(let address) = Self.checkSMB(settings.smbAddress) {
            triedConnecting = true
            if await Self.connect(to: address) != nil, let url = await openSMBFolder() { return (FolderBackend(root: url, browseSafe: true), nil) }
        }
        serverNotConnected = true
        return (nil, String(localized: "The server isn't connected."))
        #else
        serverNotConnected = true
        return (nil, String(localized: "The server isn't connected. Connect to it in the Files app (Browse, More, Connect to Server), then sync again."))
        #endif
    }

    /// The folder on the SMB share with its access started, or nil when its share is not there. Resolving may
    /// mount the share with the credentials the system keeps; it runs away from the main actor, since a server
    /// can take a while to answer.
    private func openSMBFolder() async -> URL? {
        if let share {
            let open = share.url
            if await Task.detached(priority: .utility, operation: { Self.isFolder(open) }).value { return open }
        }
        closeShare()
        guard let saved = try? Data(contentsOf: bookmarkURL(for: .smb)) else { return nil }
        let found = await Task.detached(priority: .utility) { Self.resolveShared(saved) }.value
        guard let found else { return nil }
        // The SMB setup may have been left meanwhile, or another sync opened the folder already.
        guard settings.usesSMB, share == nil else {
            if found.scoped { found.url.stopAccessingSecurityScopedResource() }
            return share?.url
        }
        if let fresh = found.fresh { try? fresh.write(to: bookmarkURL(for: .smb), options: .atomic) }
        share = OpenFolder(url: found.url, scoped: found.scoped, place: found.place)
        serverNotConnected = false
        triedConnecting = false
        if settings.smbFolderName != found.url.lastPathComponent { settings.smbFolderName = found.url.lastPathComponent }
        return found.url
    }

    nonisolated private struct SharedFolder: Sendable {
        var url: URL
        var scoped: Bool
        var fresh: Data?
        var place: String
    }

    /// Resolves the SMB folder's bookmark, mounting its share when the system can do it without asking.
    nonisolated private static func resolveShared(_ saved: Data) -> SharedFolder? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: saved, options: SecurityBookmark.resolveOptions(mounting: true), relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        let access = url.startAccessingSecurityScopedResource()
        guard isFolder(url) else {
            if access { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        return SharedFolder(url: url, scoped: access, fresh: stale ? try? SecurityBookmark.data(for: url, readOnly: false) : nil, place: place(of: url))
    }

    nonisolated private static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The server, share and path inside it, so the same folder mounted at another place is still the same.
    nonisolated private static func place(of url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeURLKey])
        guard let address = serverAddress(of: url), let volume = values?.volume else { return url.standardizedFileURL.path }
        let base = volume.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let inside = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
        return address + "|" + inside
    }

    /// The smb:// address of the share a folder is on, without the user name; nil for a folder on this device.
    nonisolated static func serverAddress(of url: URL) -> String? {
        guard let remote = try? url.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting,
              remote.scheme?.lowercased() == "smb",
              var parts = URLComponents(url: remote, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil
        parts.password = nil
        return parts.url?.absoluteString
    }

    /// A typed SMB address as a URL: "smb://" is added when no scheme is given, and "\\server\share" is read too.
    nonisolated static func checkSMB(_ text: String) -> Result<URL, SyncError> {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.other(String(localized: "Enter the server address."))) }
        if trimmed.hasPrefix("\\\\") { trimmed = "smb://" + trimmed.dropFirst(2).replacingOccurrences(of: "\\", with: "/") }
        if trimmed.lowercased().hasPrefix("cifs://") {
            return .failure(.other(String(localized: "Use smb:// instead of cifs://. The app connects with SMB 2 and 3 only.")))
        }
        let full = trimmed.contains("://") ? trimmed : "smb://" + trimmed
        guard let url = URL(string: full) ?? URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? ""),
              url.scheme?.lowercased() == "smb" else {
            return .failure(.other(String(localized: "The address starts with smb://, such as smb://nas.local/books.")))
        }
        guard let host = url.host(), !host.isEmpty else {
            return .failure(.other(String(localized: "The address needs a server name, such as smb://nas.local/books.")))
        }
        return .success(url)
    }

    /// Where the share of an smb:// address is mounted, with the rest of its path when that is there too;
    /// nil when it is not mounted.
    nonisolated static func mountedVolume(for address: URL) -> URL? {
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        guard let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return nil
        }
        let wanted = Array(address.pathComponents.dropFirst())
        for volume in volumes {
            guard let remote = try? volume.resourceValues(forKeys: Set(keys)).volumeURLForRemounting,
                  remote.scheme?.lowercased() == "smb", sameHost(remote.host(), address.host()) else { continue }
            let share = remote.pathComponents.dropFirst().first
            guard let first = wanted.first else { return volume }
            guard first.caseInsensitiveCompare(share ?? "") == .orderedSame else { continue }
            let deeper = wanted.dropFirst().reduce(volume) { $0.appendingPathComponent($1, isDirectory: true) }
            return isFolder(deeper) ? deeper : volume
        }
        return nil
    }

    /// "nas", "nas.local" and "NAS._smb._tcp.local" are the same server; "nas.local" and "nas.example.com" are
    /// not, and an IP address matches only itself.
    nonisolated static func sameHost(_ a: String?, _ b: String?) -> Bool {
        func plain(_ host: String?) -> String {
            var name = (host ?? "").lowercased()
            if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
            for suffix in [".", "._smb._tcp.local", ".local"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
            return name
        }
        let x = plain(a), y = plain(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        func isAddress(_ name: String) -> Bool {
            name.contains(":") || name.split(separator: ".").allSatisfy { $0.allSatisfy(\.isNumber) }
        }
        if isAddress(x) || isAddress(y) { return false }
        // A bare name is the first part of a full one; two full names must be the same.
        let xs = x.split(separator: "."), ys = y.split(separator: ".")
        return (xs.count == 1 || ys.count == 1) && xs.first == ys.first
    }

    #if os(macOS)
    /// Mounts an SMB share the way Finder does: the system asks for a password when it needs one and keeps it in
    /// the Keychain. Waits a while for the share to appear; its mount point, or nil.
    @discardableResult
    static func connect(to address: URL, waiting: Duration = .seconds(30)) async -> URL? {
        if let mounted = await Task.detached(operation: { mountedVolume(for: address) }).value { return mounted }
        guard NSWorkspace.shared.open(address) else { return nil }
        let end = ContinuousClock.now + waiting
        while ContinuousClock.now < end, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            if let mounted = await Task.detached(operation: { mountedVolume(for: address) }).value { return mounted }
        }
        return nil
    }

    /// "Connect": mounts the share of the SMB address and syncs. The mount point, or nil with `setupProblem` saying why.
    @discardableResult
    func connectServer() async -> URL? {
        // While the share is only being set up, the sync in use has no problem with it.
        switch Self.checkSMB(settings.smbAddress) {
        case .failure(let problem):
            if settings.usesSMB { setupProblem = describe(problem) }
            return nil
        case .success(let address):
            connecting = true
            defer { connecting = false }
            guard let mounted = await Self.connect(to: address) else {
                serverNotConnected = true
                if settings.usesSMB { setupProblem = String(localized: "The server isn't connected.") }
                return nil
            }
            serverNotConnected = false
            triedConnecting = false
            if settings.usesSMB {
                setupProblem = nil
                request()
            }
            if pendingLibrary == .smb { await checkPendingLibrary() }
            return mounted
        }
    }
    #endif

    // MARK: Files on demand

    /// Whether a book needs files fetched before it opens.
    func needsFiles(_ book: Book) -> Bool {
        #if DEBUG
        // "-uiTestDownloadFails <n>": the book's files are not here until a try after the n failing ones.
        if Self.uiTestFailingDownloads > 0, uiTestDownloadTries <= Self.uiTestFailingDownloads { return true }
        #endif
        return book.files.contains { $0.visibleCount > 0 && !store.hasLocalFile($0) }
    }

    #if DEBUG
    /// "-uiTestDownloadFails <n>" in a UI test run: the first n downloads of a book fail as if the storage were out
    /// of reach, the next one finds the files here.
    private static let uiTestFailingDownloads = UITestMode.isOn
        ? Int(CommandLine.value(after: "-uiTestDownloadFails") ?? "") ?? 0 : 0
    private var uiTestDownloadTries = 0
    #endif

    /// Whether any file of a book is not here, also one the book hides whole.
    func lacksAnyFile(_ book: Book) -> Bool {
        book.files.contains { !store.hasLocalFile($0) }
    }

    /// Fetches the files of a book that are not on this device, from wherever they are kept. Progress shows in
    /// `downloads`. With `includingHidden`, files the book hides whole come down too.
    func download(_ book: Book, includingHidden: Bool = false) async throws {
        let id = book.id
        // Shown from the start, while the storage is still being reached: the cover and the reader never wait on a
        // bare spinner.
        downloads[id] = FileDownload.start(book, source: filesStorage ?? libraryStorage, hasLocalFile: store.hasLocalFile)
        defer {
            downloads[id] = nil
            refreshMissing(force: true)
        }
        #if DEBUG
        if Self.uiTestFailingDownloads > 0 {
            uiTestDownloadTries += 1
            try? await Task.sleep(for: .milliseconds(500))
            if uiTestDownloadTries <= Self.uiTestFailingDownloads { throw SyncError.unreachable }
            return
        }
        #endif
        guard let places = await places() else { throw SyncError.unreachable }
        let center = self
        try await engine.fetchFiles(of: book, library: places.library, files: places.files, options: options(places),
                                    includingHidden: includingHidden) { fraction in
            Task { @MainActor in
                if center.downloads[id]?.shows(fraction) == true { center.downloads[id]?.fraction = fraction }
            }
        }
        // "Keep books read recently" keeps a book downloaded now as long as one just read.
        downloadedAt[id] = .now
        saveDownloads()
    }

    /// Brings the files of Reading and To read books down ahead, one book after another, while the
    /// network is Wi-Fi (neither cellular nor Low Data Mode) and the setting is on. One run at a time; what is left
    /// waits for the next sync.
    private func prefetch(_ places: Places, options: SyncOptions) {
        guard settings.prefetchOnWiFi, networkIsCheap, prefetchTask == nil else { return }
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            let candidates = await engine.prefetchCandidates()
            guard !candidates.isEmpty else {
                prefetchTask = nil
                return
            }
            prefetching = true
            let came = await engine.prefetch(library: places.library, files: places.files, options: options)
            for id in came { downloadedAt[id] = .now }
            if !came.isEmpty {
                saveDownloads()
                refreshMissing(force: true)
                Self.log.notice("Downloaded ahead on Wi-Fi: \(came.count) books")
            }
            prefetching = false
            prefetchTask = nil
        }
    }

    /// The network turned costly or the setting went off: the download ahead stops after the book it is on.
    func stopPrefetch() {
        prefetchTask?.cancel()
    }

    /// A reader shows the book; until it is closed, its files stay.
    func opened(_ id: Book.ID) {
        if waitingActivity?.activity.book != id { cancelWaitingHandoff() }
        openBooks[id, default: 0] += 1
        engine.openBooks = Set(openBooks.keys)
        stoppedWaiting.remove(id)
        // Another book opened: the reading of the others stopped.
        for other in engine.heldPlaces where other != id { readingStopped(other) }
        // Opening a book asks, like coming back to the app, when another device read it further or later.
        Task { await lookForChoice() }
    }

    func closed(_ id: Book.ID) {
        guard let count = openBooks[id] else { return }
        openBooks[id] = count > 1 ? count - 1 : nil
        engine.openBooks = Set(openBooks.keys)
        if openBooks[id] == nil {
            jumpedWhileOpen.remove(id)
            readingStopped(id)
            // Removed or merged on another device while it was open: it leaves the shelf now.
            if engine.removedWhileOpen.contains(id) || engine.mergedWhileOpen[id] != nil {
                #if DEBUG
                // A UI test run has no sync: a merge it stood in for (`-uiTestMergeAfter`) is finished here.
                if UITestMode.isOn, engine.mergedWhileOpen[id] != nil { return engine.finishMergeForTests(id) }
                #endif
                request()
            }
        }
    }

    private func pruneDownloads(since: Date) {
        let books = Set(store.books.map(\.id))
        let kept = downloadedAt.filter { $0.value >= since && books.contains($0.key) }
        guard kept.count != downloadedAt.count else { return }
        downloadedAt = kept
        saveDownloads()
    }

    private func saveDownloads() {
        let stamps = Dictionary(downloadedAt.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }, uniquingKeysWith: { a, _ in a })
        Self.defaults.set(stamps, forKey: "sync.downloadedAt")
    }

    /// True when the library records every file of the book in a store this device reaches, so the copies here
    /// can go (removing them checks the store again first). Uses what was last looked up; no network.
    func canRemoveDownload(_ book: Book) -> Bool {
        guard isOn, freesSpaceSafely, openBooks[book.id] == nil, downloads[book.id] == nil, book.files.contains(where: store.hasLocalFile)
        else { return false }
        return whereabouts[book.id]?.isReachable ?? false
    }

    // MARK: Where a book is

    /// Where the files of a book are: here, in the stores, on other devices. Kept until the next sync.
    @discardableResult
    func lookUp(_ book: Book) async -> BookWhereabouts? {
        guard isOn else { return nil }
        if let known = whereabouts[book.id] { return known }
        let found = await engine.whereabouts(of: book)
        whereabouts[book.id] = found
        return found
    }

    /// One place that holds a book's files, in plain words: "In iCloud", "On nas.local/books", "On iPhone".
    struct PlaceLine: Identifiable, Hashable {
        var id: String
        var text: String
        var systemImage: String
        /// This device can download from it now.
        var reachable: Bool
        /// The other device, when it is one: the files can be asked for from it.
        var device: String?
        var deviceName: String?
        var lastSeen: Date?
    }

    /// The places that hold every file of the book, stores first, then other devices.
    func placeLines(_ found: BookWhereabouts) -> [PlaceLine] {
        var out: [PlaceLine] = []
        for copy in found.stores where copy.files >= found.files {
            out.append(PlaceLine(id: copy.place, text: storeName(copy), systemImage: copy.isLibrary ? libraryImage : "externaldrive.connected.to.line.below",
                                 reachable: copy.reachable))
        }
        for copy in found.devices where copy.files >= found.files {
            let name = copy.name.isEmpty ? Self.kindName(copy.kind) : copy.name
            out.append(PlaceLine(id: copy.device, text: String(localized: "On \(name)"), systemImage: Self.kindImage(copy.kind), reachable: false,
                                 device: copy.device, deviceName: name, lastSeen: copy.lastSeen))
        }
        return out
    }

    /// The sign a cover shows, from what a lookup found: in the storage (by its kind), on its way there, kept on this
    /// device alone, or not on this device. Nil while sync is off or nothing is known yet.
    func coverSign(of book: Book, found: BookWhereabouts?) -> CoverSign? {
        guard isOn else { return nil }
        // Every file goes up when the files live in the storage; otherwise the books the reader keeps there do.
        return CoverSign.of(notDownloaded: notDownloaded.contains(book.id), found: found, library: libraryStorage,
                            files: filesStorage,
                            goesUp: goesUp(book),
                            uploading: engine.uploadingBooks.contains(book.id))
    }

    /// The kind of storage of the library's own folder.
    var libraryStorage: StorageKind {
        guard debugRoot == nil else { return .folder }
        switch settings.librarySync {
        case .iCloud, .off: return settings.iCloudPlace == .container ? .iCloud : .folder
        case .smb: return .smb
        case .webDAV: return .webDAV
        }
    }

    /// The kind of a files server of its own; nil when the files are kept with the library or on the devices.
    var filesStorage: StorageKind? {
        switch settings.filesPlace {
        case .smb: .smb
        case .webDAV: .webDAV
        case .library, .devices: nil
        }
    }

    private var libraryImage: String {
        settings.librarySync == .iCloud && debugRoot == nil ? "icloud" : settings.librarySync == .webDAV && debugRoot == nil ? "server.rack" : "folder"
    }

    /// A store as people say it.
    private func storeName(_ copy: BookWhereabouts.StoreCopy) -> String {
        if copy.isLibrary {
            if debugRoot != nil { return String(localized: "In the sync folder") }
            switch settings.librarySync {
            case .iCloud, .off:
                if settings.iCloudPlace == .container { return String(localized: "In iCloud") }
                return String(localized: "In the sync folder")
            case .smb:
                return smbSummary.isEmpty ? String(localized: "On the SMB share") : String(localized: "On \(smbSummary)")
            case .webDAV:
                if let name = webDAVBackend()?.summary, !name.isEmpty { return String(localized: "On \(name)") }
                return String(localized: "On the WebDAV server")
            }
        }
        if let summary = engine.filesLocation?.summary, !summary.isEmpty { return String(localized: "On \(summary)") }
        return String(localized: "On the files server")
    }

    static func kindName(_ kind: String) -> String {
        switch kind {
        case "iphone": String(localized: "iPhone")
        case "ipad": String(localized: "iPad")
        case "mac": String(localized: "Mac")
        // A product name, the same in every language.
        case "appletv": "Apple TV"
        default: String(localized: "another device")
        }
    }

    static func kindImage(_ kind: String) -> String { CoverSign.deviceSymbol(kind) }

    /// Whether this device is waiting for the files of a book from another device.
    func isRequested(_ id: Book.ID) -> Bool { engine.requestedBooks.contains(id) }

    /// "Get it from iPhone": asks the other devices for the book's files, at once. `open` opens the book once
    /// they are here.
    func request(_ book: Book, open: Bool) async throws {
        try await engine.request(book)
        stoppedWaiting.remove(book.id)
        if open { openOnArrival.insert(book.id) }
        whereabouts[book.id] = nil
        await lookUp(book)
        // The first request is when the user is asked whether a notice may tell them the book arrived; the card
        // says it waits first, and nothing waits on the answer.
        let notices = notices
        Task { await notices.requested(book.id) }
    }

    /// "Export Library": the library in one file, in a folder of the app's own, to send by
    /// AirDrop or save to Files. An earlier export is replaced.
    func exportLibrary() async throws -> (url: URL, exported: LibraryArchive.Exported) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Export", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let day = Date.now.formatted(.iso8601.year().month().day())
        let url = folder.appendingPathComponent("\(String(localized: "Library")) \(day).\(LibraryArchive.fileExtension)")
        let exported = try await LibraryArchive.export(store, stats: stats, settings: settingsToSend(), to: url)
        return (url, exported)
    }

    /// This device turned out to be a copy of `copiedFrom`: that device is still in use.
    func keepCopiedOrigin() {
        engine.keepCopiedOrigin()
    }

    /// The device this one was copied from is gone: it is forgotten in the library. Nothing is deleted.
    func forgetCopiedOrigin() async {
        try? await engine.forgetCopiedOrigin()
        peers = await engine.peers()
        whereabouts = [:]
        syncCount += 1
        request()
    }

    /// "Get All": asks the devices that hold them for these books' files, in the queue order.
    func getAll(_ ids: [Book.ID]) async throws {
        try await engine.requestAll(ids)
        for id in ids { whereabouts[id] = nil }
        request()
    }

    /// "Forget device": a device retired for good no longer counts anywhere: its head and presence go, it holds up
    /// nothing, and its places no longer move books. If it was only away, it counts again once it syncs.
    func forget(_ peer: SyncPeer) async {
        do {
            try await engine.forget(device: peer.device)
        } catch {
            // The forgetting is recorded here and goes out with the next sync.
        }
        peers = await engine.peers()
        whereabouts = [:]
        syncCount += 1
        request()
    }

    func cancelRequest(_ book: Book) async {
        openOnArrival.remove(book.id)
        stoppedWaiting.insert(book.id)
        try? await engine.cancelRequest(for: book.id)
        whereabouts[book.id] = nil
        await lookUp(book)
    }

    /// Deletes this device's copies of a book's files that the sync folder holds whole.
    @discardableResult
    func removeDownload(_ book: Book) async -> Int {
        guard openBooks[book.id] == nil, let places = await places() else { return 0 }
        let others = Set(store.books.map(\.id)).subtracting([book.id])
        let removed = await engine.evict(keepingBooksReadSince: .distantFuture, keeping: others, library: places.library,
                                         files: places.files, options: options(places), asked: true)
        if downloadedAt.removeValue(forKey: book.id) != nil { saveDownloads() }
        refreshMissing(force: true)
        return removed
    }

    /// Recomputes `notDownloaded` off the main actor, unless the books and their files are the same as last time.
    private func refreshMissing(force: Bool) {
        var hasher = Hasher()
        var items: [(id: Book.ID, storedNames: [String])] = []
        items.reserveCapacity(store.books.count)
        for book in store.books {
            hasher.combine(book.id)
            var visibleNames: [String] = []
            for file in book.files {
                hasher.combine(file.storedName)
                hasher.combine(file.visibleCount)
                if file.visibleCount > 0 { visibleNames.append(file.storedName) }
            }
            if !visibleNames.isEmpty { items.append((book.id, visibleNames)) }
        }
        let key = hasher.finalize()
        guard force || key != filesKey else { return }
        filesKey = key
        filesGeneration &+= 1
        let generation = filesGeneration
        let filesRoot = store.root.appendingPathComponent("Files", isDirectory: true)
        refreshMissingTask?.cancel()
        refreshMissingTask = Task.detached(priority: .utility) { [weak self] in
            var missing: Set<Book.ID> = []
            let fm = FileManager.default
            for item in items {
                if Task.isCancelled { return }
                if item.storedNames.contains(where: { !fm.fileExists(atPath: filesRoot.appendingPathComponent($0).path) }) {
                    missing.insert(item.id)
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.filesGeneration == generation else { return }
                if missing != self.notDownloaded { self.notDownloaded = missing }
                // A file that arrived before its book's cover gives the cover it carries meanwhile.
                let store = self.store
                Task { await store.takeOwnCovers() }
            }
        }
    }

    // MARK: Words

    /// The state of the sync in a few words, for the settings: how fresh the library here is, and when the
    /// device heard from last changed something.
    func status(now: Date = .now) -> String {
        // A store screenshot shows the settings of a library that syncs; the demo shelf itself never does.
        if UITestMode.storeDemo { return String(localized: "Up to date") }
        if engine.syncing { return String(localized: "Syncing…") }
        if waitsForConnection { return String(localized: "Offline · will sync when connected") }
        if let setupProblem { return setupProblem }
        if let error = engine.lastError { return describe(error) }
        guard let last = engine.lastSync else { return String(localized: "Not synced yet") }
        // Never "Up to date" while another device's changes are not all here: the sync went through, but some of
        // what that device published could not be read yet.
        // Each name once: two devices of one name (two iPhones) read as one, never "iPhone and iPhone".
        var named: Set<String> = []
        let behind = peers.filter { $0.notTakenIn > 0 }.map { $0.name.isEmpty ? Self.kindName($0.kind) : $0.name }
            .filter { named.insert($0).inserted }
        if !behind.isEmpty {
            return String(localized: "Not all changes from \(behind.formatted(.list(type: .and))) are here yet")
        }
        let fresh = now.timeIntervalSince(last) < 90 ? String(localized: "Up to date")
            : String(localized: "Checked \(last.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
        guard let peer = SyncPeer.lastHeard(peers) else { return fresh }
        let name = peer.name.isEmpty ? Self.kindName(peer.kind) : peer.name
        return fresh + " · " + String(localized: "\(name) changed the library \(peer.lastSeen.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
    }

    /// Whether iCloud tells this device of changes as they happen.
    var hearsChanges: Bool { watch != nil }

    /// True when the last attempt went wrong.
    var hasProblem: Bool { !engine.syncing && !waitsForConnection && (setupProblem != nil || engine.lastError != nil) }

    /// Where a book's files come from when it isn't on this device, for the book's card.
    func filesHint() -> String {
        guard isOn else { return String(localized: "Turn sync on in Settings to download the files.") }
        if let elsewhere = filesElsewhere { return notSetUp(elsewhere.summary, place: elsewhere.place) }
        let place: BookFiles = debugRoot == nil ? settings.filesPlace : debugFilesOnDevices ? .devices : debugFiles != nil ? .smb : .library
        switch place {
        case .library:
            if debugRoot != nil {
                return String(localized: "The files are in the sync folder. Opening the book downloads them.")
            }
            return switch settings.librarySync {
            case .iCloud, .off:
                settings.iCloudPlace == .container
                    ? String(localized: "The files are in iCloud. Opening the book downloads them.")
                    : String(localized: "The files are in the sync folder. Opening the book downloads them.")
            case .smb:
                String(localized: "The files are on the SMB share. Opening the book downloads them.")
            case .webDAV:
                String(localized: "The files are on the WebDAV server. Opening the book downloads them.")
            }
        case .smb:
            return String(localized: "The files are on the SMB share. Opening the book downloads them.")
        case .webDAV:
            return String(localized: "The files are on the WebDAV server. Opening the book downloads them.")
        case .devices:
            return String(localized: "The files are on another device. Opening the book downloads them while it's being read there.")
        }
    }

    private func notSetUp(_ summary: String, place: FilesPlace) -> String {
        if place == .webdav {
            return summary.isEmpty
                ? String(localized: "This book's files are kept on a WebDAV server, which this device isn't set up for. Set it up in Settings, Sync, Book files, or open the book on a device that has it.")
                : String(localized: "This book's files are kept on a WebDAV server (\(summary)), which this device isn't set up for. Set it up in Settings, Sync, Book files, or open the book on a device that has it.")
        }
        return summary.isEmpty
            ? String(localized: "This book's files are kept on an SMB share, which this device isn't set up for. Set it up in Settings, Sync, Book files, or open the book on a device that has it.")
            : String(localized: "This book's files are kept on an SMB share (\(summary)), which this device isn't set up for. Set it up in Settings, Sync, Book files, or open the book on a device that has it.")
    }

    /// An error in plain words, for the place the library is synced with.
    func describe(_ error: Error) -> String {
        if let files = error as? BookFilesError {
            switch files {
            case .onServerNotSetUp(_, let location):
                return notSetUp(location, place: engine.filesLocation?.place ?? .smb)
            case .onlyOnAnotherDevice:
                if settings.librarySync == .iCloud, !settings.currentInLibrary {
                    return String(localized: "This book is only on another device. Open it there with “Books I'm reading are always in iCloud” on, or keep book files in iCloud or on a server.")
                }
                if debugRoot != nil {
                    return String(localized: "This book is only on another device for now. Open it there: the books you're reading reach your other devices through the sync folder.")
                }
                return switch settings.librarySync {
                case .iCloud, .off:
                    settings.iCloudPlace == .container
                        ? String(localized: "This book is only on another device for now. Open it there: the books you're reading reach your other devices through iCloud.")
                        : String(localized: "This book is only on another device for now. Open it there: the books you're reading reach your other devices through the sync folder.")
                case .smb:
                    String(localized: "This book is only on another device for now. Open it there: the books you're reading reach your other devices through the SMB share.")
                case .webDAV:
                    String(localized: "This book is only on another device for now. Open it there: the books you're reading reach your other devices through the WebDAV server.")
                }
            }
        }
        let server = settings.librarySync == .webDAV && debugRoot == nil
        let share = settings.librarySync == .smb && debugRoot == nil
        guard let sync = error as? SyncError else { return error.localizedDescription }
        if sync == SyncEngine.libraryNotHereYet { return String(localized: "Looking for your library in iCloud…") }
        switch sync {
        case .unreachable where share:
            return String(localized: "The folder on the server can't be reached. Check that the server is on and connected.")
        case .unauthorized where share:
            return String(localized: "Access to the folder on the server was lost. Choose it again.")
        case .unreachable:
            return server ? String(localized: "The server can't be reached. Check the address and the connection.")
                          : String(localized: "The sync folder can't be reached. Check that iCloud Drive is on and the folder is still there.")
        case .unauthorized:
            return server ? String(localized: "The server didn't accept the user name or password.")
                          : String(localized: "Access to the sync folder was lost. Choose it again.")
        case .notFound(let path):
            return String(localized: "\(path) is missing from the sync folder.")
        case .conflict:
            return String(localized: "The sync folder changed during the sync. It will try again.")
        case .full:
            return String(localized: "There is no space left in the sync folder.")
        case .busy:
            return String(localized: "Syncing…")
        case .other(let message):
            return message
        }
    }
}

// MARK: Holders and requests

extension SyncCenter {
    /// The route that opens a book whose file is not here, from what the storage and the other devices say now. When
    /// the route asks another device, the request is written at once (the reader waits for it).
    func route(for book: Book, downloading: Bool = false, stalled: Bool = false) async -> (step: OpenRoute.Step, inputs: OpenRoute.Inputs) {
        let inputs = await engine.openRoute(of: book, downloading: downloading, stalled: stalled)
        let step = OpenRoute.step(inputs)
        if OpenRoute.asks(step), !isRequested(book.id), !stoppedWaiting.contains(book.id) {
            try? await request(book, open: false)
        }
        return (step, inputs)
    }

    /// What a holder of a book's files is doing about it, in a few words: getting it, the reason it waits, or
    /// what to do there.
    static func holderLine(_ holder: OpenRoute.Holder) -> String {
        let name = holder.name.isEmpty ? kindName(holder.kind) : holder.name
        switch holder.reason {
        case .wifi?: return String(localized: "\(name) is on cellular: waiting for Wi-Fi")
        case .lowdata?: return String(localized: "\(name) is in Low Data Mode: waiting")
        case .space?: return String(localized: "\(name) has no space to send it")
        case .quota?: return String(localized: "iCloud is full: \(name) can't send it")
        case nil:
            return holder.answers ? String(localized: "Getting it from \(name)…") : String(localized: "Waiting for \(name): open Just Read there")
        }
    }

    /// "Last seen on iPhone, 12 Oct." for a book no device holds now.
    static func lastSeenLine(_ seen: (name: String, at: Date)?) -> String? {
        guard let seen else { return nil }
        let name = seen.name.isEmpty ? String(localized: "another device") : seen.name
        return String(localized: "Last seen on \(name), \(seen.at.formatted(.dateTime.day().month()))")
    }

    /// The books other devices ask this device for, as the last sync found.
    var askedOfMe: [AskedBook] { engine.askedOfMe }

    /// "Send now": the books asked for go with the next sync, whatever the network.
    func sendNow(_ asked: [AskedBook]) {
        engine.sendNow(asked)
        request(.user)
    }

    /// The files of the books asked for, to send by AirDrop.
    func files(of asked: [AskedBook]) -> [URL] {
        asked.compactMap { store.book($0.book) }.flatMap { book in
            book.files.filter { $0.visibleCount > 0 && store.hasLocalFile($0) }.map(store.fileURL)
        }
    }

    /// A file from outside (AirDrop, "Choose the File…", a watched folder) whose bytes are a missing file of a live
    /// library book fills it, checked by its hash: the book opens with no question and no second book. `only` keeps it
    /// to one book. Returns the book filled.
    /// Books an import gave back their missing copy, found by the library's hash of the file: shown as here, and no
    /// longer asked of other devices.
    func filled(_ ids: [Book.ID]) async {
        for id in ids { whereabouts[id] = nil }
        refreshMissing(force: true)
        for id in ids {
            guard let book = store.book(id), !needsFiles(book) else { continue }
            openOnArrival.remove(id)
            try? await engine.cancelRequest(for: id)
        }
    }

    @discardableResult
    func fill(from url: URL, only: Book.ID? = nil) async -> Book.ID? {
        guard let id = await engine.placeReceivedFile(url, only: only) else { return nil }
        whereabouts[id] = nil
        refreshMissing(force: true)
        if let book = store.book(id), !needsFiles(book) {
            openOnArrival.remove(id)
            try? await engine.cancelRequest(for: id)
        }
        return id
    }

    /// The books this device let go of whose copy the storage no longer has, in words for the Sync popover; nil
    /// while there are none.
    var evictedMissingLine: String? {
        let count = engine.evictedMissing.count
        guard count > 0 else { return nil }
        return libraryStorage == .iCloud ? String(localized: "Books no longer in iCloud: \(count)")
            : String(localized: "Books no longer on the server: \(count)")
    }
}
