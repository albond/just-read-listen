import Foundation
import Observation
import ReaderCore

/// Which parts of the library a sync carries. Book maps (titles, covers, files of a book) always travel.
public struct SyncOptions: Sendable {
    /// Upload book files the sync folder lacks. Files are never downloaded by a sync, only by `fetchFiles`.
    public var files: Bool
    /// Reading positions, bookmarks and highlights.
    public var positions: Bool
    /// Reading statuses and finished dates.
    public var statuses: Bool
    /// The app's settings blob, through `settingsProvider` and `settingsApplier`.
    public var settings: Bool
    /// Reading statistics.
    public var stats: Bool
    /// This device's settings as they are now; nil when there are none to share.
    public var settingsProvider: (@MainActor @Sendable () -> Data?)?
    /// Takes settings another device changed later.
    public var settingsApplier: (@MainActor @Sendable (Data) -> Void)?
    /// When this device's settings were last changed; nil when that is not known, so the sync's time stands in.
    public var settingsEdited: (@MainActor @Sendable () -> Date?)?
    /// The synced settings the reader changed on this device since they last went out, and the groups this device
    /// syncs (`SettingChanges`). It decides only a setting the sync has not taken or sent from this device yet (a new
    /// install, a setting an update adds, a group switched on): the reader's change goes out, else the library's
    /// value is taken, else the setting only fills the gap, older than any edit. Nil: no change of the reader's is
    /// known, every group the provider gives is this device's.
    public var settingChanges: (@MainActor @Sendable () -> SettingChanges)?
    /// This device's settings as the provider would give them, read without any side effect: after a sync applied the
    /// library's settings, a setting the app holds otherwise than they came (clamped, unknown to this build) is
    /// remembered as held, not sent. Unlike `settingsProvider` it hands the sync no change of the reader's, so a
    /// change made while the sync runs stays to be sent. Nil: nothing is remembered as held.
    public var heldSettings: (@MainActor @Sendable () -> Data?)?
    /// The settings the provider gave are recorded for the library, for good: what they carry goes out with this sync or,
    /// should it stop before publishing, with the next one. The reader's changes handed to the sync through the provider
    /// went out, though the sync may still throw after this.
    public var settingsRecorded: (@MainActor @Sendable () -> Void)?
    /// How many transfers run at once.
    public var parallel: Int
    /// What the files backend of `sync(library:files:current:options:)` is, recorded in `library.json`; nil
    /// tells it from the backend (WebDAV, else a shared folder taken for SMB). Ignored when files stay on the
    /// devices or live in the library's own folder.
    public var filesPlace: FilesPlace?
    /// The files backend's server and folder as people should read it ("nas.local/books"), without credentials;
    /// nil takes the backend's own summary.
    public var filesSummary: String?
    /// Covers missing from a store may be put there in bulk (the repair index). False on a network
    /// that is constrained (Low Data Mode) or expensive (cellular, a hotspot): the covers this device's own changes
    /// name still go, the backfill waits for a better network.
    public var coverBackfill = true
    /// The network is in Low Data Mode (constrained): of the covers missing here only those of the books on screen
    /// (`SyncEngine.visibleBooks`) or open come down; the others wait until they are shown or the network is free.
    public var lowData = false

    public init(files: Bool = true, positions: Bool = true, statuses: Bool = true, settings: Bool = true, stats: Bool = true,
                settingsProvider: (@MainActor @Sendable () -> Data?)? = nil,
                settingsApplier: (@MainActor @Sendable (Data) -> Void)? = nil,
                settingsEdited: (@MainActor @Sendable () -> Date?)? = nil,
                settingChanges: (@MainActor @Sendable () -> SettingChanges)? = nil,
                heldSettings: (@MainActor @Sendable () -> Data?)? = nil,
                settingsRecorded: (@MainActor @Sendable () -> Void)? = nil, parallel: Int = 4,
                filesPlace: FilesPlace? = nil, filesSummary: String? = nil) {
        self.files = files
        self.positions = positions
        self.statuses = statuses
        self.settings = settings
        self.stats = stats
        self.settingsProvider = settingsProvider
        self.settingsApplier = settingsApplier
        self.settingsEdited = settingsEdited
        self.settingChanges = settingChanges
        self.heldSettings = heldSettings
        self.settingsRecorded = settingsRecorded
        self.parallel = parallel
        self.filesPlace = filesPlace
        self.filesSummary = filesSummary
    }
}

extension SyncOptions {
    /// These options with `coverBackfill` set.
    public func with(coverBackfill: Bool) -> SyncOptions {
        var copy = self
        copy.coverBackfill = coverBackfill
        return copy
    }

    /// These options with `lowData` set.
    public func with(lowData: Bool) -> SyncOptions {
        var copy = self
        copy.lowData = lowData
        return copy
    }
}

/// What one sync did.
public struct SyncReport: Sendable, Equatable {
    /// The core pass (pull, project, record, push, places) was published; what follows is transfers.
    public var corePassDone = false
    /// Book maps written to the sync folder, removals included.
    public var booksUp = 0
    /// Books that arrived or changed here.
    public var booksDown = 0
    public var filesUp = 0
    public var coversUp = 0
    public var coversDown = 0
    /// Books that took their file's own cover again, their named one missing everywhere too long.
    public var coversRetaken: [Book.ID] = []
    /// Covers re-encoded here to the canonical size.
    public var coversReencoded = 0
    /// The covers the books on the shelf name, and how many of them are on this device ("Covers 983 of 1000").
    public var coversNamed = 0
    public var coversHere = 0
    /// Books removed here because another device removed them, and books whose removal was sent.
    public var removed = 0
    /// Sections both sides had changed; the later change was kept, marks were joined.
    public var conflicts = 0
    public var settingsUp = false
    public var settingsDown = false
    /// Files of the books being read put in, and taken out of, the library's `current/` folder; in format 2, pinned
    /// in the library's `blobs/`.
    public var currentUp = 0
    public var currentRemoved = 0
    /// Book files whose hash was worked out on this device.
    public var filesHashed = 0
    /// Files put where another device that asked for them can reach them.
    public var filesServed = 0
    /// Books this device asked for whose files came.
    public var requestsFulfilled: [Book.ID] = []
    /// Blobs, covers and old files the janitor deleted.
    public var blobsRemoved = 0
    /// Where the library says the book files are kept, which may be a place this device is not set up for.
    public var filesLocation: FilesLocation?
    /// Books changed here while the sync ran, or left for later because they were: another sync should follow.
    public var changesDuringSync = false
    /// Covers and book files in place whose upload the provider (iCloud Drive) has not finished: no `x` record
    /// names them and no device frees a copy on their strength until it has. Each sync looks again.
    public var awaitingUpload = 0
    /// Why the provider is not uploading them, when it says: `.full` for a full iCloud.
    public var uploadError: SyncError?
    public var date: Date

    public init(date: Date) { self.date = date }

    /// The files counted in `awaitingUpload`, each once however many steps found it waiting.
    var waitingPaths: Set<String> = []

    /// Counts copies left waiting for the provider's upload, and keeps the reason it gave.
    mutating func noteWaiting(_ outcomes: [BlobStore.PutOutcome]) {
        for outcome in outcomes { noteWaiting(outcome.path, error: outcome.uploadError) }
    }

    /// Counts a file left waiting for the provider's upload, once. Of the reasons given, a full iCloud is the one
    /// told; otherwise the same one whatever order the files were looked at in.
    mutating func noteWaiting(_ path: String, error: SyncError?) {
        waitingPaths.insert(path)
        awaitingUpload = waitingPaths.count
        guard let error, uploadError != .full else { return }
        if error == .full || uploadError == nil || error.localizedDescription < (uploadError?.localizedDescription ?? "") { uploadError = error }
    }
}

/// Keeps the library in step with a sync folder, in sync format 2: each device publishes its edits as ops through
/// one small head file, other devices read only the heads that changed, and snapshots keep the folder small. A
/// folder of format 1 (a small map per book) is migrated on the first sync. Book files go up once and come down
/// only when a book is opened.
@MainActor
@Observable
public final class SyncEngine {
    public private(set) var syncing = false
    public private(set) var lastSync: Date?
    public private(set) var lastError: SyncError?
    /// 0...1 while syncing.
    public internal(set) var progress: Double = 0
    /// Whether books changed here while the last sync ran, whether it finished or failed: another sync should
    /// follow to send them.
    public internal(set) var changesDuringSync = false
    /// Where the library says the book files are kept, as last read; nil before the first sync.
    public internal(set) var filesLocation: FilesLocation?
    /// Covers and book files the last sync left waiting for the provider to upload them, and why, when it says
    /// (`.full` for a full iCloud). The rest of the sync went through.
    public internal(set) var awaitingUpload = 0
    public internal(set) var uploadError: SyncError?
    /// The books whose files are going up to a store right now: their covers say "Uploading", no other book's.
    public internal(set) var uploadingBooks: Set<Book.ID> = []
    /// What the last sync that went through did (covers here of those named, files waiting for the provider).
    public internal(set) var lastReport: SyncReport?

    public let store: LibraryStore
    public let stats: ReadingStats
    public let deviceID: String
    public let stateURL: URL

    /// How long a removed book or mark is remembered.
    public static let tombstoneLifetime: TimeInterval = 90 * 24 * 3600
    /// A device's current list not renewed for this long counts as gone.
    static let currentLifetime: TimeInterval = 30 * 24 * 3600
    /// A device renews its current list this often even when it did not change.
    static let currentRenewal: TimeInterval = 7 * 24 * 3600

    @ObservationIgnored var state: SyncState
    /// The clock, replaceable in tests.
    @ObservationIgnored var clock: () -> Date = { .now }
    /// Downloads of book files under way, one per book.
    @ObservationIgnored private var fetching: [Book.ID: (token: UUID, task: Task<Void, Error>)] = [:]
    /// Syncs in format 1 only, as builds before format 2 did; for the tests of that format, which migration still
    /// runs once.
    @ObservationIgnored var legacyFormat = false
    /// An import of another library into this one (a folder import): the sync only adds and changes. No book is
    /// taken off the shelf, no stored file or cover is deleted, and this device's removals not sent yet stay to be
    /// sent by its own sync.
    @ObservationIgnored public var importOnly = false
    /// The session of format 2 with the library last synced.
    @ObservationIgnored var v2: EngineSession?
    /// The library this device last synced with, once a sync of format 2 has read it; nil before that.
    public var libraryID: UUID? { v2?.library }
    /// Whether a request for files was made or withdrawn while a sync ran, after that sync may have announced.
    @ObservationIgnored var requestsDuringSync = false
    /// How this device names itself to the others.
    @ObservationIgnored public var deviceInfo = DeviceInfo(name: SyncEngine.defaultDeviceName, kind: SyncEngine.defaultDeviceKind,
                                                           app: SyncEngine.appVersion)
    /// When snapshots are written and old files go; replaceable in tests.
    @ObservationIgnored var snapshotPolicy = SnapshotPolicy()
    /// How many bytes of book files one sync hashes at most; the rest wait for the next sync.
    @ObservationIgnored package var blobHashBudget: Int64 = 2 << 30
    /// How long a cover that could not be fetched waits before it is looked for again, after the first miss, the
    /// second and so on; after the last of these, `coverRetryLimit` each time. A sync that runs
    /// sooner (the Sync button, the app coming to the front, a change notice) does not look before the wait is over.
    @ObservationIgnored public var coverRetries: [TimeInterval] = [2, 5, 15, 60, 300]
    @ObservationIgnored public var coverRetryLimit: TimeInterval = 30 * 60
    /// How many covers one sync re-encodes to the canonical size at most, on the janitor device.
    @ObservationIgnored public var coverReencodePerSync = 100
    /// How many covers one sync looks for in each store for the repair index at most; the rest wait for the
    /// next sync, so a first pass over a large library on a slow server stays short.
    @ObservationIgnored public var coverRepairPerSync = 50
    /// How long a cover the library names may be missing from the store before a device holding the book's file
    /// puts the file's own cover on the book instead.
    @ObservationIgnored public var coverRetakeAfter: TimeInterval = 7 * 24 * 3600
    /// Books being read here now. A place changed in one of them stays on this device until reading stops (the
    /// app takes the book out of this set then and syncs), and the places other devices publish do not move it
    /// on the shelf meanwhile.
    @ObservationIgnored public var heldPlaces: Set<Book.ID> = []
    /// Why books of the same file were not folded into one at the last sync that found some (`mergeSameFiles`); nil
    /// when nothing held a fold back. Written to the log when it changes.
    @ObservationIgnored public internal(set) var foldHeldBack: String?
    /// Books open in a reader here. One removed on another device meanwhile is taken off the shelf (into Recently
    /// Deleted) only once it is closed.
    @ObservationIgnored public var openBooks: Set<Book.ID> = []
    /// The books whose covers are on screen now, as the shelf reports them: within a status and a time of reading,
    /// their covers and files go first (`SyncPriority`), and in Low Data Mode only their covers (and those of the
    /// open books) are downloaded.
    @ObservationIgnored public var visibleBooks: Set<Book.ID> = []
    /// The reader asked to start a new library while the search for one has no definite answer (offline): the next
    /// sync that finds no `library.json` makes one. Used once.
    @ObservationIgnored public var startNewLibrary = false
    /// How long a device that holds nothing of the library yet waits, sync after sync, for what the other devices'
    /// heads say it lacks while that is still on its way (CloudKit's first fetch, iCloud Drive's downloads), before
    /// it puts on the shelf what it has.
    @ObservationIgnored public var behindWait: TimeInterval = 10 * 60
    /// The sync running now was asked to keep to the covers on screen (`SyncOptions.lowData`).
    @ObservationIgnored var coversOnlyVisible = false
    /// The library last synced says it was migrated from format 1 in its folder (`LibraryInfo.fromFormat1`).
    @ObservationIgnored var libraryFromFormat1 = false
    /// Open books another device removed, waiting for their reader to close.
    public internal(set) var removedWhileOpen: Set<Book.ID> = []
    /// Open books another device merged into a book of the same files, with that book: not removed, the reader goes
    /// on in the keeper.
    public internal(set) var mergedWhileOpen: [Book.ID: Book.ID] = [:]
    /// Books whose place goes out with the next sync that looks at the shelf, even if reading went on (and held it
    /// again) since: reading stopped, or a safety publish fell due, perhaps while another sync was still running.
    @ObservationIgnored public var placesDue: Set<Book.ID> = []
    /// Books whose place here was reached by a jump (contents, search, a bookmark, the scroll bar) since it was
    /// last published.
    @ObservationIgnored var jumpedPlaces: Set<Book.ID> = []
    /// The thresholds of the reading rule ("Continue from another device"), as the settings hold them.
    @ObservationIgnored public var continueRule = ContinueRule()
    /// Each book's reading here by the reading rule: the session under way and the device's real place. Kept in
    /// the engine's memory at each sync and taken back after a launch.
    @ObservationIgnored public internal(set) var readings: [Book.ID: RealReading] = [:]
    /// The books the voice reads aloud here now, with when it started: their places say so (`FilePos.al`).
    @ObservationIgnored public var aloudBooks: [Book.ID: Date] = [:]
    /// iCloud's key-value store, where the places published last travel ahead of the log; nil where it cannot be
    /// used.
    @ObservationIgnored public var placeStore: (any PlaceKeyValueStore)?
    /// The furthest share of each book that any device reached, as of the last sync. It never goes down, so an
    /// accidental return to the start leaves progress as it was.
    public internal(set) var furthest: [Book.ID: Double] = [:]
    /// Books kept on this device only (`localOnlyBooks`), as last read from or written to their file: the shelf's
    /// cover signs ask for it on every redraw.
    var localOnlyKept: Set<Book.ID> = []

    // Holders and requests.

    /// The app is in the foreground (a Mac app: running); false once it leaves; nil when the app does not say. The
    /// head says so (`fg`), and a holder in the foreground serves a request first.
    @ObservationIgnored public var foreground: Bool?
    /// Why this device does not send files other devices ask for now: on cellular (`wifi`) or in Low Data Mode
    /// (`lowdata`); nil on a free network. The head says so (`hr`), and the asker shows it.
    @ObservationIgnored public var networkHold: HoldReason?
    /// The hashes the reader said to send whatever the network (the holder's "Send now").
    @ObservationIgnored public var sendAnyway: Set<String> = []
    /// Every book file that reaches this device stays (the "keep all" setting): its presence says it keeps them.
    @ObservationIgnored public var keepsAllFiles = true
    /// Books this device let go of whose copy the store no longer has, as the last sync found.
    public internal(set) var evictedMissing: Set<Book.ID> = []
    /// Books other devices ask this device for, as the last sync found.
    public internal(set) var askedOfMe: [AskedBook] = []

    // The files rule (`EngineRule.swift`).

    /// The files rule this device is set up with; nil keeps the way of builds before it: every file in a files
    /// store, and the books in `current` pinned in the library while the files live elsewhere.
    @ObservationIgnored public var fileRule: FileRule?
    /// The reader changed the rule on this device since it last went out: it is written to the library at the next
    /// sync that may (the rule level), over what the library holds.
    @ObservationIgnored public var fileRuleEdited = false
    /// The books the reader put in storage on this device ("Upload to iCloud") before pins were synced; published
    /// once as pins when every device reads them, then the synced pins stand instead (`pins`).
    @ObservationIgnored public var localPins: Set<Book.ID> = []
    /// Pins and unpins made here with when, waiting for the rule level to go out; kept on disk beside the outbox
    /// (`pin-edits.json`) so a quit before the next sync loses none. Nil until read from there.
    @ObservationIgnored var pinEdits: [Book.ID: BookPin]?
    /// Copies the rule no longer wants are released (still only when every device heard from lately reads
    /// the rule). Off: the dry run only, the plan worked out, shown and logged, nothing let go by the rule. Off by
    /// default; the app sets it from its rollout setting (`JRLRuleReleases` in Info.plist), so the build that turns
    /// real releases on changes that one value.
    @ObservationIgnored public var ruleReleases = false
    /// The rule the library holds, once every device heard from lately reads the rule level; nil before that.
    public internal(set) var syncedRule: FileRule?
    /// The library's rule as this device last took it or wrote it (the app keeps it between launches): a rule here
    /// that still equals it only lags behind the library and follows it; one that differs is this device's own,
    /// and a different library rule from another device is then asked about (`ruleQuestion`).
    @ObservationIgnored public var knownRule: FileRule?
    /// Another device keeping its files in the same store chose another rule than this device's own: asked
    /// once; until answered (`answerRuleQuestion`), this device goes on by its own rule and writes neither.
    public internal(set) var ruleQuestion: RuleQuestion?
    /// The books this device announced as read now at its last sync, kept in the library while the files live
    /// elsewhere: those the rule wants as current books, the open ones and the pins.
    public internal(set) var currentInStorage: Set<Book.ID> = []
    /// The books whose files the uploads of the last sync took, as the rule worked them out: every book (`all`, a
    /// files store without a rule) or these; nil before the rule's part of a sync ran (`filesGoUp`).
    @ObservationIgnored var filesGoingUp: (all: Bool, books: Set<Book.ID>)?
    /// The books pinned in storage: synced pins once every device reads them, this device's own until then.
    public internal(set) var pins: Set<Book.ID> = []
    /// Whether `pins` are the synced ones.
    public internal(set) var pinsSynced = false
    /// What the rule does now (the dry run), as the last sync worked it out; nil without a rule or a files store.
    public internal(set) var filePlan: FilePlan?
    /// The books whose files are only on this device: no store holds them and no other device says it does.
    public internal(set) var onlyHere = FilePlan.Item()
    /// For each other device (by its id), how many books only it holds.
    public internal(set) var onlyThere: [String: Int] = [:]
    /// The books of `onlyHere`, and of `onlyThere` by device, for the lists in Settings › Devices.
    public internal(set) var onlyHereBooks: [Book.ID] = []
    public internal(set) var onlyThereBooks: [String: [Book.ID]] = [:]
    /// This device turned out to be a copy of another (restored from a backup, moved by Quick Start or Migration
    /// Assistant) and took a new id: the device it was copied from, until the reader keeps or forgets it.
    public internal(set) var copiedFrom: CopiedDevice?

    public init(store: LibraryStore, stats: ReadingStats, deviceID: String, stateURL: URL) {
        self.store = store
        self.stats = stats
        self.deviceID = deviceID
        self.stateURL = stateURL
        // The shelf's clock: edits are dated by it, and their ops are stamped by those dates.
        clock = { [unowned store] in store.clock() }
        let read = (try? Data(contentsOf: stateURL)).flatMap { try? SyncCoding.decoder().decode(SyncState.self, from: $0) }
        state = read ?? SyncState()
        lastSync = state.lastSync
        filesLocation = state.filesLocation
        localOnlyKept = readLocalOnlyBooks()
    }

    /// The statuses of books that count as current unless the reader chose others: the ones being read or meant to be.
    public static let currentStatuses: Set<ReadingStatus> = [.reading, .toRead, .paused]

    /// The books that count as current: those open now, and those of the chosen statuses that were read in the last
    /// `days` days (any time when `days` is 0). A book never opened counts by its status alone.
    public func currentBooks(open: Set<Book.ID>, statuses: Set<ReadingStatus> = SyncEngine.currentStatuses,
                             days: Int = 0) -> Set<Book.ID> {
        let since = days > 0 ? clock().addingTimeInterval(-Double(days) * 24 * 3600) : nil
        return Set(store.books.filter { book in
            if open.contains(book.id) { return true }
            guard statuses.contains(book.status) else { return false }
            guard let since, let read = book.lastRead else { return true }
            return read >= since
        }.map(\.id))
    }

    /// Forgets what was known of the sync folder, for example when another folder is chosen.
    public func reset() {
        forgetSyncState()
        resetV2()
    }

    /// Forgets what the last syncs told of the library (format 1 state, last sync, where the files live).
    func forgetSyncState() {
        state = SyncState()
        lastSync = nil
        lastReport = nil
        filesLocation = nil
        try? FileManager.default.removeItem(at: stateURL)
    }

    /// Writes the sync state. Throws when it cannot be written, so a sync whose state is not on disk never counts
    /// as done.
    func saveState() throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyncCoding.encoder().encode(state).write(to: stateURL, options: .atomic)
    }

    // MARK: Sync

    /// Brings the library and the sync folder in step, with the book files in the same folder. Safe to repeat
    /// after it was interrupted.
    @discardableResult
    public func sync(with backend: any SyncBackend, options: SyncOptions = SyncOptions()) async throws -> SyncReport {
        try await perform(backend, .library, current: [], options)
    }

    /// Brings the library in step with `library`, which holds the book maps, covers, statistics and settings,
    /// while the book files live in `files`: the library backend itself, another one (a server), or nil for
    /// only on the devices. While the files live elsewhere, the library backend also keeps the files of the
    /// books in `current` (see `currentBooks(open:)`) in `current/`, so they can be read on any device.
    @discardableResult
    public func sync(library: any SyncBackend, files: (any SyncBackend)?, current: Set<Book.ID>,
                     options: SyncOptions = SyncOptions()) async throws -> SyncReport {
        try await perform(library, Self.mode(library: library, files: files, options: options), current: current, options)
    }

    /// Where the book files live, as this device is set up.
    enum FilesMode {
        case library
        case devices
        case separate(any SyncBackend, place: FilesPlace, summary: String)

        var place: FilesPlace {
            switch self {
            case .library: .library
            case .devices: .devices
            case .separate(_, let place, _): place
            }
        }

        var summary: String {
            if case .separate(_, _, let summary) = self { return summary }
            return ""
        }

        /// The backend whose `files/` holds every book file; nil when they stay on the devices.
        func backend(_ library: any SyncBackend) -> (any SyncBackend)? {
            switch self {
            case .library: library
            case .devices: nil
            case .separate(let backend, _, _): backend
            }
        }

        var isLibrary: Bool {
            if case .library = self { return true }
            return false
        }

        var isSeparate: Bool {
            if case .separate = self { return true }
            return false
        }

        var key: String { "\(place.rawValue)|\(summary)" }
    }

    static func mode(library: any SyncBackend, files: (any SyncBackend)?, options: SyncOptions) -> FilesMode {
        guard let files else { return .devices }
        if options.filesPlace == .library || same(library, files) { return .library }
        let place: FilesPlace
        switch options.filesPlace {
        case .smb?, .webdav?: place = options.filesPlace!
        case .devices?: return .devices
        default: place = files is WebDAVBackend ? .webdav : .smb
        }
        return .separate(files, place: place, summary: options.filesSummary ?? files.summary)
    }

    /// Whether two backends are one place: the same object, or the same address.
    static func same(_ a: any SyncBackend, _ b: any SyncBackend) -> Bool {
        if type(of: a) is AnyClass, type(of: b) is AnyClass, (a as AnyObject) === (b as AnyObject) { return true }
        guard let left = a.address, let right = b.address else { return false }
        return left == right
    }

    private func perform(_ backend: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, _ options: SyncOptions) async throws -> SyncReport {
        guard !syncing else { throw SyncError.busy }
        syncing = true
        changesDuringSync = false
        requestsDuringSync = false
        progress = 0
        lastError = nil
        let revision = store.revision
        defer { syncing = false }
        do {
            // A library file here that cannot be read may hide books, removals and edits: nothing is put on the
            // shelf over it, and nothing taken off, until it reads again.
            guard store.retryStoredLibrary() else { throw Self.libraryUnreadable }
            guard store.retryUnwrittenShelf() else { throw Self.libraryNotSaved }
            var report = legacyFormat ? try await run(backend, mode, current: current, options)
                                      : try await runV2(backend, mode, current: current, options)
            await publishRequestsMadeDuringSync()
            if !legacyFormat {
                state.filesLocation = filesLocation
                state.lastSync = report.date
                try saveState()
            }
            report.changesDuringSync = report.changesDuringSync || changesDuringSync || store.revision != revision
            changesDuringSync = report.changesDuringSync
            awaitingUpload = report.awaitingUpload
            uploadError = report.uploadError
            lastReport = report
            lastSync = report.date
            progress = 1
            return report
        } catch {
            await publishRequestsMadeDuringSync()
            changesDuringSync = changesDuringSync || store.revision != revision
            lastError = error as? SyncError ?? .other(error.localizedDescription)
            throw error
        }
    }

    static let libraryUnreadable = SyncError.other("The library on this device can't be read right now. Sync waits until it can.")
    /// The books a sync brought could not be written to the library here: the sync stops and they come again.
    static let libraryNotSaved = SyncError.other("The library on this device could not be saved. Sync tries again later.")

    /// One sync in format 1. Format 2 runs it once more when it migrates a folder.
    func run(_ backend: any SyncBackend, _ mode: FilesMode, current: Set<Book.ID>, _ options: SyncOptions) async throws -> SyncReport {
        let now = SyncCoding.second(clock())
        var report = SyncReport(date: now)
        let parallel = max(1, options.parallel)

        // The folder's library: a new or another one means nothing known of it holds.
        let top = try await backend.list("")
        let here = FilesLocation(place: mode.place, summary: mode.summary, changed: now, device: deviceID)
        if let header = top.first(where: { $0.name == "library.json" }) {
            if header.signature != state.librarySignature || state.library == nil || state.filesLocation == nil {
                let read = try SyncCoding.decode(LibraryHeader.self, from: try await backend.read("library.json"))
                guard read.format <= 1 else { throw SyncError.other("The sync folder was written by a newer version of the app.") }
                if read.created != state.library { state = SyncState(library: read.created) }
                state.librarySignature = header.signature
                state.filesLocation = read.files
            }
        } else {
            try await backend.write(try SyncCoding.encode(LibraryHeader(format: 1, created: now, files: here)), to: "library.json")
            state = SyncState(library: now)
            state.filesLocation = here
        }
        // Where the files live is written when the library does not say yet, or when it was changed here. A device
        // that only joins, or was never set up the same way, leaves what another device set.
        if let created = state.library {
            let changedHere = state.ownFiles != nil && state.ownFiles != mode.key
            let recorded = state.filesLocation
            if recorded == nil || (changedHere && recorded?.isSamePlace(as: here) != true) {
                try await backend.write(try SyncCoding.encode(LibraryHeader(format: 1, created: created, files: here)), to: "library.json")
                state.filesLocation = here
                state.librarySignature = nil
            }
        }
        state.ownFiles = mode.key
        filesLocation = state.filesLocation
        report.filesLocation = state.filesLocation
        let filesBackend = mode.backend(backend)
        var folders = ["books", "covers", "stats"]
        if mode.isLibrary { folders.append("files") } else { folders.append("current") }
        for folder in folders where !top.contains(where: { $0.name == folder }) {
            try await backend.ensureFolder(folder)
        }
        if case .separate(let files, _, _) = mode, options.files { try await files.ensureFolder("files") }
        progress = 0.05

        var bookItems: [UUID: RemoteItem] = [:]
        for item in try await backend.list("books") where item.name.hasSuffix(".json") {
            if let id = UUID(uuidString: String(item.name.dropLast(5))) { bookItems[id] = item }
        }
        // Book files: in the library's own folder, on the files backend, or nowhere when they stay on the devices.
        // A library's files/ left from before the files moved is still looked after.
        let libraryFiles = mode.isLibrary || top.contains(where: { $0.name == "files" })
            ? Dictionary(try await backend.list("files").map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        var fileItems: [String: RemoteItem] = [:]
        switch mode {
        case .library: fileItems = libraryFiles
        case .devices: break
        case .separate(let files, _, _):
            fileItems = Dictionary(try await files.list("files").map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        }
        let coverItems = Dictionary(try await backend.list("covers").map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

        // What is learned is kept apart until the folder holds this device's changes, so a sync cut short
        // repeats from what was known before.
        var next = state

        // Only maps that changed there, or whose book changed here, are read. A book known here that is gone
        // from the shelf without being removed (its record could not be read, say) is read to be put back.
        let locals = Dictionary(store.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let removedHere = store.removedIDs
        let ids = Set(bookItems.keys).union(locals.keys).union(next.books.keys)
        var toRead: [UUID] = []
        for id in ids {
            guard let item = bookItems[id] else { continue }
            if let known = next.books[id] {
                let changedHere = locals[id].map { isDirty($0, known, options) } ?? (removedHere[id] == nil)
                if item.signature != known.signature || changedHere { toRead.append(id) }
            } else if next.gone[id] != item.signature {
                toRead.append(id)
            }
        }
        var records: [UUID: BookRecord] = [:]
        var unreadable: Set<UUID> = []
        let fetched = try await Self.concurrently(toRead, limit: parallel * 2) { id -> (UUID, Data?) in
            do {
                return (id, try await backend.read("books/\(id.uuidString).json"))
            } catch let error as SyncError where error != .unreachable && error != .unauthorized {
                // One map that cannot be read now is left as it was known, and read again next time.
                return (id, nil)
            }
        }
        for (id, data) in fetched {
            if let data, let record = try? SyncCoding.decoder().decode(BookRecord.self, from: data), record.id == id { records[id] = record }
            else { unreadable.insert(id) }
        }
        progress = 0.3

        // Merging.
        var applies: [UUID: Book] = [:]
        var removals: Set<UUID> = []
        var writes: [UUID: (record: BookRecord, sync: SyncState.BookSync?)] = [:]
        var conflicts: [UUID: Int] = [:]
        var postponed = false

        /// Merges a book here with its map there and notes what is to be put on the shelf and written.
        func settle(_ id: UUID, _ local: Book, _ record: BookRecord, _ item: RemoteItem) {
            let merged = merge(local: local, remote: record, known: state.books[id], options: options, now: now)
            conflicts[id] = merged.conflicts
            applies[id] = merged.book != local ? merged.book : nil
            if merged.record != record {
                writes[id] = (merged.record, merged.sync)
                next.books[id] = state.books[id]
            } else {
                writes[id] = nil
                var sync = merged.sync
                sync.signature = item.signature
                next.books[id] = sync
            }
        }

        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            if unreadable.contains(id) { continue }
            let local = locals[id]
            let known = next.books[id]
            let item = bookItems[id]
            let record = records[id]
            if let record, let removed = record.removed {
                if local != nil { removals.insert(id) }
                next.books[id] = nil
                next.gone[id] = item?.signature ?? ""
                next.removedAt = (next.removedAt ?? [:]).merging([id: removed]) { _, new in new }
                continue
            }
            guard let item else {
                // No map in the folder is never taken for a removal: a folder still arriving, or one cleared by
                // hand, looks the same. Only a removal record removes a book; this one's map is written again.
                guard let local else { next.books[id] = nil; continue }
                let merged = merge(local: local, remote: nil, known: nil, options: options, now: now)
                writes[id] = (merged.record, merged.sync)
                continue
            }
            guard let local else {
                if removedHere[id] != nil {
                    // Removed here: the removal goes to the folder, unless it holds one already.
                    if next.gone[id] != item.signature { writes[id] = (BookRecord(id: id, removed: now), nil) }
                } else if let record, var book = Self.book(from: record) {
                    // A book from another device, or one missing here without being removed: its map and cover
                    // come now, its files when it is opened.
                    book.id = id
                    applies[id] = book
                    next.books[id] = knowledge(of: book, record: record, signature: item.signature, keeping: nil)
                }
                continue
            }
            guard let record else {
                // Removed elsewhere before this device ever synced it.
                if known == nil, next.gone[id] != nil { removals.insert(id) }
                continue
            }
            settle(id, local, record, item)
        }
        for id in next.gone.keys where bookItems[id] == nil && writes[id] == nil {
            next.gone[id] = nil
            next.removedAt?[id] = nil
        }
        // Removal records past their lifetime are cleared, whether or not they were read this time.
        var expired: [UUID] = []
        for (id, signature) in next.gone {
            guard let item = bookItems[id], writes[id] == nil else { continue }
            let removed = next.removedAt?[id] ?? (signature == item.signature ? item.modified : nil)
            if let removed, now.timeIntervalSince(removed) > Self.tombstoneLifetime { expired.append(id) }
        }

        // Covers come before the books that show them.
        var shelf = locals.filter { !removals.contains($0.key) }
        for (id, book) in applies { shelf[id] = book }
        let coverDownloads = Set(shelf.values.compactMap(\.coverName)).filter { name in
            coverItems[name] != nil && !FileManager.default.fileExists(atPath: store.coversFolder.appendingPathComponent(name).path)
        }
        let coversFolder = store.coversFolder
        let gotCovers = try await Self.concurrently(Array(coverDownloads), limit: parallel) { name in
            let part = coversFolder.appendingPathComponent(".\(name).\(UUID().uuidString).part")
            do {
                try await backend.download("covers/\(name)", to: part, progress: nil)
                try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(name))
                try FileManager.default.moveItem(at: part, to: coversFolder.appendingPathComponent(name))
            } catch {
                try? FileManager.default.removeItem(at: part)
                throw error
            }
            return name
        }
        report.coversDown = gotCovers.count
        progress = 0.4

        // The reader may have changed a book while the folder was read. Each such book is merged again with
        // what the shelf holds now, with nothing awaited between that and putting it on the shelf, so no change
        // made here is lost. One removed here meanwhile, or changed while it was to be removed, waits for the
        // next sync.
        for id in Set(applies.keys).union(removals) {
            guard let snapshot = locals[id] else { continue }
            let current = store.book(id)
            guard current != snapshot else { continue }
            guard let current, !removals.contains(id), let record = records[id], let item = bookItems[id] else {
                removals.remove(id)
                applies[id] = nil
                writes[id] = nil
                next.books[id] = state.books[id]
                next.gone[id] = state.gone[id]
                next.removedAt?[id] = state.removedAt?[id]
                postponed = true
                continue
            }
            settle(id, current, record, item)
        }
        // The books go on the shelf first, so a book a merge elsewhere handed files to lists them before the book
        // merged away leaves. A removal record of format 1 cannot tell a removal from such a merge, and the keeper's
        // map may come only later, so the removed book's stored files and cover are kept here, unlisted.
        guard store.applyRemote(applies.values.sorted { $0.id.uuidString < $1.id.uuidString }, keepingOldCovers: importOnly)
        else { throw Self.libraryNotSaved }
        if importOnly { removals.removeAll() }
        for id in removals.sorted(by: { $0.uuidString < $1.uuidString }) { removeKeepingFiles(id) }
        report.booksDown = applies.count
        report.removed = removals.count
        report.conflicts = conflicts.values.reduce(0, +)

        // Covers and maps go up; a map lists files that follow it.
        let coverUploads = Set(shelf.values.compactMap(\.coverName)).filter { name in
            coverItems[name] == nil && FileManager.default.fileExists(atPath: coversFolder.appendingPathComponent(name).path)
        }
        report.coversUp = try await Self.concurrently(Array(coverUploads), limit: parallel) { name in
            try await backend.upload(coversFolder.appendingPathComponent(name), to: "covers/\(name)")
        }.count
        let encoded = try writes.sorted { $0.key.uuidString < $1.key.uuidString }.map { ($0.key, try SyncCoding.encode($0.value.record)) }
        let written = try await Self.concurrently(encoded, limit: parallel * 2) { id, data in
            try await backend.write(data, to: "books/\(id.uuidString).json")
            return id
        }
        var sentRemovals: [UUID] = []
        for id in written {
            guard let entry = writes[id] else { continue }
            if var sync = entry.sync {
                sync.signature = nil
                next.books[id] = sync
            } else {
                next.books[id] = nil
                next.gone[id] = ""
                next.removedAt = (next.removedAt ?? [:]).merging([id: entry.record.removed ?? now]) { _, new in new }
                sentRemovals.append(id)
                report.removed += 1
            }
            report.booksUp += 1
        }
        state = next
        try saveState()
        // Removals the folder holds now, or held already, need not be sent again; an import's folder is not where
        // they are sent.
        if !importOnly {
            store.forgetRemovals(sentRemovals + removedHere.keys.filter { id in
                locals[id] == nil && (bookItems[id] == nil || next.gone[id] != nil) && writes[id] == nil
            })
        }
        for id in expired {
            try await backend.remove("books/\(id.uuidString).json")
            state.removedAt?[id] = nil
        }
        progress = 0.6

        // Files the files backend lacks.
        if options.files, let filesBackend {
            let missing = store.books.flatMap(\.files).filter { fileItems[$0.storedName] == nil && store.hasLocalFile($0) }
            let uploads = missing.map { (url: store.fileURL($0), name: $0.storedName) }
            report.filesUp = try await Self.concurrently(uploads, limit: parallel) { upload in
                try await filesBackend.upload(upload.url, to: "files/\(upload.name)")
            }.count
        }
        progress = 0.8

        // The books being read, kept in the library's folder while their files live elsewhere.
        try await syncCurrent(backend, mode, current: options.files ? current : [], books: bookItems,
                              unreadable: !unreadable.isEmpty, now: now, report: &report)
        progress = 0.85

        // Files and covers no map lists are left where they are: no map listing them is no proof that a copy is
        // anywhere else (a map still on its way, or a removal that should go to Recently Deleted first). Format 2
        // looks after what is left with its own verified rules.

        if options.stats { try await syncStats(backend) }
        if options.settings, options.settingsProvider != nil || options.settingsApplier != nil {
            try await syncSettings(backend, top: top, options: options, now: now, report: &report)
        }

        state.lastSync = now
        try saveState()
        report.changesDuringSync = postponed
        return report
    }

    /// Takes a book off the shelf for a removal record of format 1, keeping its stored files and cover where they are
    /// even when no book lists them any more: the record may be the other half of a merge whose keeper has not
    /// arrived, and the copy here may be the only one.
    func removeKeepingFiles(_ id: UUID) {
        guard let book = store.book(id) else { return }
        store.removeRemote(id, keepingFiles: Set(book.files.map(\.storedName)), keepingCover: true)
    }

    // MARK: Book maps

    /// Whether a book changed here since the last sync, in a part this sync carries.
    private func isDirty(_ book: Book, _ known: SyncState.BookSync, _ options: SyncOptions) -> Bool {
        for (part, hash) in hashes(of: book, options) where known.sections[part]?.hash != hash { return true }
        return false
    }

    private func enabled(_ part: BookPart, _ options: SyncOptions) -> Bool {
        switch part {
        case .meta, .layout, .replacements: true
        case .status: options.statuses
        case .position, .bookmarks, .highlights: options.positions
        }
    }

    private func hashes(of book: Book, _ options: SyncOptions) -> [BookPart: String] {
        var found: [BookPart: String] = [:]
        for part in BookPart.allCases where enabled(part, options) { found[part] = Self.hash(part, of: book) }
        return found
    }

    static func hash(_ part: BookPart, of book: Book) -> String {
        switch part {
        case .meta: SyncCoding.hash(book.syncMeta)
        case .status: SyncCoding.hash(book.syncStatus)
        case .layout: SyncCoding.hash(book.syncLayout)
        case .position: SyncCoding.hash(book.syncPlace)
        case .bookmarks: marksHash(book.bookmarks)
        case .highlights: marksHash(book.highlights)
        case .replacements: SyncCoding.hash(book.replacements)
        }
    }

    static func marksHash<Item: SyncMark>(_ items: [Item]) -> String {
        SyncCoding.hash(items.sorted { $0.id.uuidString < $1.id.uuidString })
    }

    /// A book as its map describes it; nil for a map without the parts every book has.
    static func book(from record: BookRecord) -> Book? {
        guard let meta = record.meta, let layout = record.layout else { return nil }
        var book = Book(id: record.id, title: "", author: "", files: [])
        book.syncMeta = meta.value
        book.syncLayout = layout.value
        if let status = record.status { book.syncStatus = status.value }
        if let place = record.position { book.syncPlace = place.value }
        if let marks = record.bookmarks { book.bookmarks = marks.value.items }
        if let marks = record.highlights { book.highlights = marks.value.items }
        if let replacements = record.replacements { book.replacements = replacements.value }
        book.edited = [BookPart.meta.rawValue: meta.changed, BookPart.layout.rawValue: layout.changed]
        if let status = record.status { book.edited[BookPart.status.rawValue] = status.changed }
        if let replacements = record.replacements { book.edited[BookPart.replacements.rawValue] = replacements.changed }
        return book
    }

    /// What is known after a sync of `book` against `record`. Parts in `keeping` that this sync left alone keep
    /// what was known of them.
    private func knowledge(of book: Book, record: BookRecord, signature: String?, keeping old: SyncState.BookSync?,
                      skipped: Set<BookPart> = []) -> SyncState.BookSync {
        func changed(_ part: BookPart) -> Date? {
            switch part {
            case .meta: record.meta?.changed
            case .status: record.status?.changed
            case .layout: record.layout?.changed
            case .position: record.position?.changed
            case .bookmarks: record.bookmarks?.changed
            case .highlights: record.highlights?.changed
            case .replacements: record.replacements?.changed
            }
        }
        var sections: [BookPart: SyncState.Section] = [:]
        for part in BookPart.allCases {
            if skipped.contains(part) {
                sections[part] = old?.sections[part]
            } else if let date = changed(part) {
                sections[part] = SyncState.Section(hash: Self.hash(part, of: book), changed: date)
            }
        }
        return SyncState.BookSync(signature: signature, sections: sections,
                                  bookmarks: skipped.contains(.bookmarks) ? old?.bookmarks ?? [] : book.bookmarks.map(\.id),
                                  highlights: skipped.contains(.highlights) ? old?.highlights ?? [] : book.highlights.map(\.id),
                                  files: record.layout?.value.files.map(\.storedName) ?? book.files.map(\.storedName),
                                  cover: record.meta?.value.coverName ?? book.coverName)
    }

    struct Merged {
        var book: Book
        var record: BookRecord
        var sync: SyncState.BookSync
        var conflicts: Int
    }

    /// One side's value of a part, chosen against the other.
    struct Choice<Value: Codable & Hashable & Sendable> {
        var value: Value
        var stamp: Stamped<Value>
        var fromRemote: Bool
        var conflict: Bool
    }

    /// Picks between this device's value of a part and the folder's. A side changed when its value differs
    /// from what both held after the last sync; when both did, the later edit wins. `edited` is when this
    /// device's value was edited, nil when that is not known; `fallback` then stands in for it.
    /// With nothing known of the last sync (a new folder, or the state was reset), the folder's value stands
    /// unless this device's edit is dated later.
    private func choose<Value: Codable & Hashable & Sendable>(_ local: Value, edited: Date?, fallback: Date, _ remote: Stamped<Value>?,
                                                             known: SyncState.Section?) -> Choice<Value> {
        let localHash = SyncCoding.hash(local)
        let localTime = SyncCoding.second(edited ?? fallback)
        guard let remote else {
            let time = known.map { $0.hash == localHash ? $0.changed : localTime } ?? localTime
            return Choice(value: local, stamp: Stamped(value: local, changed: time, device: deviceID), fromRemote: false, conflict: false)
        }
        let remoteHash = SyncCoding.hash(remote.value)
        // The same either way: this device keeps its own copy, the folder its stamp.
        if localHash == remoteHash { return Choice(value: local, stamp: remote, fromRemote: false, conflict: false) }
        let mine = Stamped(value: local, changed: localTime, device: deviceID)
        guard let known else {
            if let edited, Self.later(SyncCoding.second(edited), deviceID, than: remote) {
                return Choice(value: local, stamp: mine, fromRemote: false, conflict: false)
            }
            return Choice(value: remote.value, stamp: remote, fromRemote: true, conflict: false)
        }
        let localChanged = known.hash != localHash
        let remoteChanged = known.hash != remoteHash
        if localChanged, !remoteChanged { return Choice(value: local, stamp: mine, fromRemote: false, conflict: false) }
        if !localChanged { return Choice(value: remote.value, stamp: remote, fromRemote: true, conflict: false) }
        let localWins = Self.later(localTime, deviceID, than: remote)
        return localWins ? Choice(value: local, stamp: mine, fromRemote: false, conflict: true)
                         : Choice(value: remote.value, stamp: remote, fromRemote: true, conflict: true)
    }

    /// Whether a change at `time` on `device` comes after the one `remote` is stamped with; the device id
    /// settles a tie.
    static func later<Value>(_ time: Date, _ device: String, than remote: Stamped<Value>) -> Bool {
        time > remote.changed || (time == remote.changed && device > remote.device)
    }

    /// The value finally kept for a part, stamped: the chosen stamp when nothing moved it, the folder's when it
    /// equals the folder's, else a new one.
    private func stamp<Value: Codable & Hashable & Sendable>(_ value: Value, _ choice: Choice<Value>, _ remote: Stamped<Value>?,
                                                            now: Date) -> Stamped<Value> {
        if value == choice.stamp.value || SyncCoding.hash(value) == SyncCoding.hash(choice.stamp.value) { return choice.stamp }
        if let remote, SyncCoding.hash(value) == SyncCoding.hash(remote.value) { return remote }
        return Stamped(value: value, changed: now, device: deviceID)
    }

    /// Bookmarks or highlights of both sides joined by id. A mark removed on one side, after both had it, stays
    /// removed; one both changed takes the later side's version.
    private func mergeMarks<Item: SyncMark>(_ local: [Item], _ remote: Stamped<Marks<Item>>?, known: SyncState.Section?,
                                            knownIDs: [UUID], now: Date) -> (items: [Item], fromRemote: Set<UUID>, stamp: Stamped<Marks<Item>>, conflict: Bool) {
        let localIDs = Set(local.map(\.id))
        let remoteItems = remote?.value.items ?? []
        var removed = remote?.value.removed ?? [:]
        let remoteIDs = Set(remoteItems.map(\.id))
        for id in knownIDs where !localIDs.contains(id) && removed[id.uuidString] == nil && remoteIDs.contains(id) {
            removed[id.uuidString] = now
        }
        removed = removed.filter { now.timeIntervalSince($0.value) <= Self.tombstoneLifetime }
        let localHash = Self.marksHash(local)
        let remoteHash = Self.marksHash(remoteItems)
        let localChanged = known.map { $0.hash != localHash } ?? true
        let remoteChanged = remote == nil ? false : known.map { $0.hash != remoteHash } ?? true
        let remoteTime = remote?.changed ?? .distantPast
        // With nothing known of the last sync, a mark both sides have in different versions takes the folder's.
        let preferLocal = !remoteChanged || (known != nil && localChanged && (now > remoteTime || (now == remoteTime && deviceID > (remote?.device ?? ""))))
        var merged: [UUID: Item] = [:]
        var fromRemote: Set<UUID> = []
        for item in remoteItems where removed[item.id.uuidString] == nil {
            merged[item.id] = item
            fromRemote.insert(item.id)
        }
        for item in local where removed[item.id.uuidString] == nil {
            if let theirs = merged[item.id], theirs != item, !preferLocal { continue }
            merged[item.id] = item
            fromRemote.remove(item.id)
        }
        var items = merged.values.sorted { $0.created != $1.created ? $0.created > $1.created : $0.id.uuidString < $1.id.uuidString }
        if Self.marksHash(items) == localHash { items = local }
        let marks = Marks(items: items, removed: removed)
        let stamp: Stamped<Marks<Item>>
        if let remote, Self.marksHash(remote.value.items) == Self.marksHash(items), remote.value.removed == removed { stamp = remote }
        else { stamp = Stamped(value: marks, changed: now, device: deviceID) }
        return (items, fromRemote, stamp, known != nil && localChanged && remoteChanged && localHash != remoteHash)
    }

    /// Merges this device's book with its map in the folder, section by section. Places follow their chapters
    /// when the files they were laid out over are not the files kept.
    private func merge(local: Book, remote: BookRecord?, known: SyncState.BookSync?, options: SyncOptions, now: Date) -> Merged {
        var book = local
        var record = BookRecord(id: local.id)
        var conflicts = 0
        var skipped: Set<BookPart> = []
        func section(_ part: BookPart) -> SyncState.Section? { known?.sections[part] }
        // A part taken from the folder keeps the date it was edited there.
        func took<Value>(_ part: BookPart, _ choice: Choice<Value>) {
            if choice.fromRemote { book.edited[part.rawValue] = choice.stamp.changed }
        }

        let meta = choose(local.syncMeta, edited: local.editTime(.meta), fallback: now, remote?.meta, known: section(.meta))
        book.syncMeta = meta.value
        record.meta = meta.stamp
        took(.meta, meta)
        if meta.conflict { conflicts += 1 }

        let layout = choose(local.syncLayout, edited: local.editTime(.layout), fallback: now, remote?.layout, known: section(.layout))
        book.syncLayout = layout.value
        record.layout = layout.stamp
        took(.layout, layout)
        if layout.conflict { conflicts += 1 }
        let kept = layout.value.files
        let remoteFiles = remote?.layout?.value.files ?? local.files
        func place(_ position: ReadingPosition, fromRemote: Bool) -> ReadingPosition {
            let from = fromRemote ? remoteFiles : local.files
            return from == kept ? position : LibraryStore.moved(position, from: from, to: kept)
        }

        if options.statuses {
            let status = choose(local.syncStatus, edited: local.editTime(.status), fallback: now, remote?.status, known: section(.status))
            book.syncStatus = status.value
            record.status = status.stamp
            took(.status, status)
            if status.conflict { conflicts += 1 }
        } else {
            record.status = remote?.status
            skipped.insert(.status)
        }

        if options.positions {
            let chosen = choose(local.syncPlace, edited: local.lastRead, fallback: now, remote?.position, known: section(.position))
            var value = chosen.value
            value.position = value.position.map { place($0, fromRemote: chosen.fromRemote) }
            book.syncPlace = value
            record.position = stamp(value, chosen, remote?.position, now: now)
            if chosen.conflict { conflicts += 1 }

            let bookmarks = mergeMarks(local.bookmarks, remote?.bookmarks, known: section(.bookmarks), knownIDs: known?.bookmarks ?? [], now: now)
            book.bookmarks = bookmarks.items.map { mark in
                var mark = mark
                mark.position = place(mark.position, fromRemote: bookmarks.fromRemote.contains(mark.id))
                return mark
            }
            record.bookmarks = book.bookmarks == bookmarks.items ? bookmarks.stamp
                : Stamped(value: Marks(items: book.bookmarks, removed: bookmarks.stamp.value.removed), changed: now, device: deviceID)
            if bookmarks.conflict { conflicts += 1 }

            let highlights = mergeMarks(local.highlights, remote?.highlights, known: section(.highlights), knownIDs: known?.highlights ?? [], now: now)
            book.highlights = highlights.items.map { mark in
                var mark = mark
                mark.position = place(mark.position, fromRemote: highlights.fromRemote.contains(mark.id))
                return mark
            }
            record.highlights = book.highlights == highlights.items ? highlights.stamp
                : Stamped(value: Marks(items: book.highlights, removed: highlights.stamp.value.removed), changed: now, device: deviceID)
            if highlights.conflict { conflicts += 1 }
        } else {
            record.position = remote?.position
            record.bookmarks = remote?.bookmarks
            record.highlights = remote?.highlights
            skipped.formUnion([.position, .bookmarks, .highlights])
            // Places this sync does not carry still follow their chapters into the files kept.
            if local.files != kept { LibraryStore.relayout(&book, from: local.files) }
        }

        let replacements = choose(local.replacements, edited: local.editTime(.replacements), fallback: now, remote?.replacements,
                                  known: section(.replacements))
        book.replacements = replacements.value
        record.replacements = replacements.stamp
        took(.replacements, replacements)
        if replacements.conflict { conflicts += 1 }

        return Merged(book: book, record: record, sync: knowledge(of: book, record: record, signature: nil, keeping: known, skipped: skipped),
                      conflicts: conflicts)
    }

    // MARK: Statistics and settings

    /// Writes this device's own days, reads the other devices' that changed, and gives their sum to `stats`.
    private func syncStats(_ backend: any SyncBackend) async throws {
        let items = try await backend.list("stats")
        let own = Self.safeName(deviceID) + ".json"
        let data = try SyncCoding.encode(stats.days)
        let hash = SyncCoding.hash(stats.days)
        if hash != state.ownStats || !items.contains(where: { $0.name == own }) {
            try await backend.write(data, to: "stats/\(own)")
            state.ownStats = hash
        }
        let names = Set(items.map(\.name))
        for name in state.others.keys where !names.contains(name) { state.others[name] = nil }
        for item in items where item.name != own && item.name.hasSuffix(".json") && !item.name.hasPrefix(".") {
            guard state.others[item.name]?.signature != item.signature else { continue }
            guard let days = try? SyncCoding.decode([String: DayStats].self, from: try await backend.read("stats/\(item.name)")) else { continue }
            state.others[item.name] = SyncState.DeviceStats(signature: item.signature, days: days)
        }
        var combined: [String: DayStats] = [:]
        for entry in state.others.values {
            for (day, s) in entry.days {
                ReadingStats.add(s, forDay: day, into: &combined)
            }
        }
        stats.setOthers(combined)
    }

    private func syncSettings(_ backend: any SyncBackend, top: [RemoteItem], options: SyncOptions, now: Date,
                              report: inout SyncReport) async throws {
        let local = options.settingsProvider?()
        let item = top.first { $0.name == "settings.json" }
        let localChanged = local.map { SyncCoding.hash($0) != state.settings?.hash } ?? false
        var remote: Stamped<Data>?
        if let item, item.signature != state.settingsSignature || localChanged {
            // A copy there that cannot be read now (still in the cloud, a server error, a damaged file) is left
            // alone: writing this device's settings over it would lose another device's newer ones.
            guard let data = try? await backend.read("settings.json"),
                  let read = try? SyncCoding.decode(SettingsRecord.self, from: data) else { return }
            remote = read.settings
        } else if item != nil {
            // Unchanged in the folder and here: nothing to do.
            return
        }
        guard let local else {
            if let remote, SyncCoding.hash(remote.value) != state.settings?.hash {
                options.settingsApplier?(remote.value)
                report.settingsDown = true
                state.settings = SyncState.Section(hash: SyncCoding.hash(remote.value), changed: remote.changed)
                state.settingsSignature = item?.signature
            }
            return
        }
        let choice = choose(local, edited: options.settingsEdited?(), fallback: now, remote, known: state.settings)
        if choice.fromRemote {
            options.settingsApplier?(choice.value)
            report.settingsDown = true
        }
        if choice.stamp != remote {
            try await backend.write(try SyncCoding.encode(SettingsRecord(settings: choice.stamp)), to: "settings.json")
            report.settingsUp = true
            state.settingsSignature = nil
        } else {
            state.settingsSignature = item?.signature
        }
        state.settings = SyncState.Section(hash: SyncCoding.hash(choice.value), changed: choice.stamp.changed)
    }

    /// A device id as a file name.
    static func safeName(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let name = String(id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return name.isEmpty ? "device" : name
    }

    // MARK: Files on demand

    /// Downloads the files of a book that are not on this device, before it is opened. Files the book hides
    /// whole are left in the folder. `progress` gets 0...1 over the bytes to fetch, from any thread. A second
    /// call for a book whose files are on their way waits for that download, then fetches whatever is still
    /// missing.
    public func fetchFiles(of book: Book, with backend: any SyncBackend, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await fetch(book, sources: [(backend, "files")], blobs: [backend], mode: .library, progress: progress)
    }

    /// Downloads the files of a book that are not on this device, from wherever they are kept: the library's own
    /// `files/` when the files live there, the library's `current/`, then the files backend (nil when the files
    /// stay on the devices). A file found nowhere throws `BookFilesError` when it is kept where this device
    /// cannot reach it. With `includingHidden`, files the book hides whole come down too.
    public func fetchFiles(of book: Book, library: any SyncBackend, files: (any SyncBackend)?, options: SyncOptions = SyncOptions(),
                           includingHidden: Bool = false, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let mode = Self.mode(library: library, files: files, options: options)
        var sources: [(any SyncBackend, String)] = []
        var blobs: [any SyncBackend] = [library]
        switch mode {
        case .library:
            sources = [(library, "files"), (library, "current")]
        case .devices:
            // A library's files/ left from before the files moved may still hold it.
            sources = [(library, "current"), (library, "files")]
        case .separate(let backend, _, _):
            sources = [(library, "current"), (backend, "files"), (library, "files")]
            blobs = [backend, library]
        }
        try await fetch(book, sources: sources, blobs: blobs, mode: mode, includingHidden: includingHidden, progress: progress)
    }

    private func fetch(_ book: Book, sources: [(any SyncBackend, String)], blobs: [any SyncBackend], mode: FilesMode,
                       includingHidden: Bool = false, progress: (@Sendable (Double) -> Void)?) async throws {
        while let running = fetching[book.id] { _ = try? await running.task.value }
        let token = UUID()
        let task = Task { @MainActor in
            // Cleared by the download itself, so a caller waiting for it never finds it still listed.
            defer { if self.fetching[book.id]?.token == token { self.fetching[book.id] = nil } }
            try await self.download(book, sources: sources, blobs: blobs, mode: mode, includingHidden: includingHidden,
                                    progress: progress)
        }
        fetching[book.id] = (token, task)
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func download(_ book: Book, sources: [(any SyncBackend, String)], blobs: [any SyncBackend], mode: FilesMode,
                          includingHidden: Bool, progress: (@Sendable (Double) -> Void)?) async throws {
        let missing = book.files.filter { (includingHidden || $0.visibleCount > 0) && !store.hasLocalFile($0) }
        guard !missing.isEmpty else {
            progress?(1)
            return
        }
        let total = Double(max(1, missing.reduce(0) { $0 + max(1, $1.byteCount) }))
        var done = 0
        for file in missing {
            let target = store.fileURL(file)
            // Its own name, so no other download ever writes to it.
            let part = store.filesFolder.appendingPathComponent(".\(file.storedName).\(UUID().uuidString).part")
            let before = Double(done)
            let share = Double(max(1, file.byteCount))
            // Each place in turn; one that lacks the file, or fails, gives way to the next. By its hash first, when
            // the library names the file by it, checked against it.
            var failure: Error?
            var got = false
            let report: @Sendable (Double) -> Void = { fraction in progress?((before + share * min(max(fraction, 0), 1)) / total) }
            if !legacyFormat, let sha = v2?.memory.hashes[file.id] {
                let me = MigrationV1.dev(ofLegacy: Self.safeName(deviceID))
                let candidates = blobs.enumerated().map { (store: $0.element, evictCached: $0.offset == blobs.count - 1) }
                let blobResult = try await fetchBlobFile(file, sha: sha, me: me, candidates: candidates, rethrowConnectivity: false,
                                                         progress: report)
                got = blobResult.fetched
                if failure == nil { failure = blobResult.firstFailure }
            }
            for (backend, folder) in sources where !got {
                do {
                    try await backend.download("\(folder)/\(file.storedName)", to: part) { fraction in
                        progress?((before + share * min(max(fraction, 0), 1)) / total)
                    }
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: part, to: target)
                    got = true
                    break
                } catch {
                    try? FileManager.default.removeItem(at: part)
                    if error is CancellationError || Task.isCancelled { throw error }
                    if case SyncError.notFound = error { continue }
                    if failure == nil { failure = error }
                }
            }
            if !got { throw failure ?? nowhere(file, mode) }
            done += max(1, file.byteCount)
        }
        progress?(1)
    }

    /// Why a file was found nowhere this device can reach.
    private func nowhere(_ file: BookFile, _ mode: FilesMode) -> Error {
        let name = file.originalName.isEmpty ? file.storedName : file.originalName
        let recorded = filesLocation ?? state.filesLocation
        switch recorded?.place {
        case .smb?, .webdav?:
            // Kept on a server; this device is not set up for that one.
            if let recorded, case .separate(_, let place, let summary) = mode, place == recorded.place, summary == recorded.summary {
                return SyncError.notFound(file.storedName)
            }
            return BookFilesError.onServerNotSetUp(file: name, location: recorded?.summary ?? "")
        case .devices?:
            return BookFilesError.onlyOnAnotherDevice(file: name)
        case .library?, nil:
            if case .devices = mode { return BookFilesError.onlyOnAnotherDevice(file: name) }
            return SyncError.notFound(file.storedName)
        }
    }

    /// Frees space: deletes this device's copies of book files that the sync folder holds whole, for books not
    /// read since `date`. Books in `keeping` (the one open, say) keep theirs. `asked`: the reader asked for it
    /// ("Remove Download"), not the setting. Returns how many files went.
    @discardableResult
    public func evict(keepingBooksReadSince date: Date, keeping: Set<Book.ID> = [], with backend: any SyncBackend,
                      asked: Bool = false) async -> Int {
        if !legacyFormat {
            guard let session = v2 else { return 0 }
            return await evictV2(session, places: blobPlaces(backend, .library), keepingBooksReadSince: date, keeping: keeping,
                                 asked: asked)
        }
        return await evict(keepingBooksReadSince: date, keeping: keeping, durable: [backend])
    }

    /// Frees space as `evict(keepingBooksReadSince:keeping:with:)` does, with the files kept as
    /// `sync(library:files:current:options:)` keeps them. A copy goes only when a place that keeps it for good
    /// holds it whole: the files backend (the library's own `files/` when that is where the files live). A copy in
    /// `current/` does not count, as it leaves once nobody reads the book; with the files only on the devices,
    /// no copy goes.
    @discardableResult
    public func evict(keepingBooksReadSince date: Date, keeping: Set<Book.ID> = [], library: any SyncBackend,
                      files: (any SyncBackend)?, options: SyncOptions = SyncOptions(), asked: Bool = false) async -> Int {
        let mode = Self.mode(library: library, files: files, options: options)
        if !legacyFormat {
            guard let session = v2 else { return 0 }
            return await evictV2(session, places: blobPlaces(library, mode), keepingBooksReadSince: date, keeping: keeping,
                                 asked: asked)
        }
        return switch mode {
        case .library: await evict(keepingBooksReadSince: date, keeping: keeping, durable: [library])
        case .devices: 0
        case .separate(let backend, _, _): await evict(keepingBooksReadSince: date, keeping: keeping, durable: [backend])
        }
    }

    private func evict(keepingBooksReadSince date: Date, keeping: Set<Book.ID>, durable: [any SyncBackend]) async -> Int {
        var remote: [String: RemoteItem] = [:]
        var reached = false
        for backend in durable {
            guard let items = try? await backend.list("files") else { continue }
            reached = true
            for item in items where !item.isFolder && remote[item.name] == nil { remote[item.name] = item }
        }
        guard reached else { return 0 }
        var count = 0
        for book in store.books where !keeping.contains(book.id) && (book.lastRead ?? book.added) < date {
            let safe = book.files.filter { file in
                guard store.hasLocalFile(file), let item = remote[file.storedName] else { return false }
                let size = (try? FileManager.default.attributesOfItem(atPath: store.fileURL(file).path)[.size] as? Int) ?? -1
                // A file still only in the cloud may not tell its size; it is there all the same. One the provider
                // has not uploaded is not.
                return BlobStore.whole(item, size: Int64(size))
            }
            store.removeLocalCopies(of: safe)
            count += safe.count
        }
        return count
    }

    // MARK: Transfers

    /// Runs `body` for each item, at most `limit` at once; the results in no particular order.
    nonisolated static func concurrently<Item: Sendable, Result: Sendable>(_ items: [Item], limit: Int,
                                                                          _ body: @escaping @Sendable (Item) async throws -> Result) async throws -> [Result] {
        guard !items.isEmpty else { return [] }
        return try await withThrowingTaskGroup(of: Result.self) { group in
            var results: [Result] = []
            var next = 0
            for _ in 0..<min(limit, items.count) {
                let item = items[next]
                group.addTask { try await body(item) }
                next += 1
            }
            while let result = try await group.next() {
                results.append(result)
                if next < items.count {
                    let item = items[next]
                    group.addTask { try await body(item) }
                    next += 1
                }
            }
            return results
        }
    }
}

#if canImport(UIKit)
import UIKit
#endif

extension SyncEngine {
    /// The device's own name as the system gives it, for the other devices to show.
    static var defaultDeviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #elseif canImport(UIKit)
        MainActor.assumeIsolated { UIDevice.current.name }
        #else
        ""
        #endif
    }

    /// "mac", "ipad", "iphone" or "appletv".
    static var defaultDeviceKind: String {
        #if os(macOS)
        "mac"
        #elseif os(tvOS)
        "appletv"
        #elseif canImport(UIKit)
        MainActor.assumeIsolated { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
        #else
        "other"
        #endif
    }

    /// The app's version and build, such as "1.4(210)".
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "2.0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version)(\(build))"
    }
}
