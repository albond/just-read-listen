#if DEBUG && os(iOS)
import Darwin
#endif
import Library
import Observation
import ReaderCore
import SwiftUI
import WatchLink
#if os(iOS) || os(visionOS)
import AVFAudio
import ImageIO
import UIKit
import WatchConnectivity
#endif
#if os(iOS)
import MediaPlayer
#endif

/// The phone's side of the Apple Watch remote. It tells the watch what is being read and what the voice is doing,
/// and carries out what the watch asks of the narrator. Every open book's narrator registers here; the one that
/// is reading, or else the one of the book on screen, is the one the watch controls. On the Mac and the iPad it
/// does nothing.
@Observable
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    /// A book the watch asked to open; the shelf opens it and calls `openHandled()`.
    private(set) var openRequest: Book.ID?
    /// The book whose reader is on screen, from the shelf. A narrator of a book put away is not the watch's,
    /// unless it is still reading.
    @ObservationIgnored var presented: Book.ID? {
        didSet { if presented != oldValue { schedulePushIfStarted() } }
    }

    @ObservationIgnored private var store: LibraryStore?
    @ObservationIgnored private var settings: AppSettings?
    @ObservationIgnored private var narrators: [Weak] = []
    /// A book the watch asked to hear: reading starts as soon as it is open.
    @ObservationIgnored private var pendingListen: (id: Book.ID, until: Date, asked: Date, reissued: Bool)?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var activated = false
    /// Commands that came before the app had its library and settings, carried out once it has them.
    @ObservationIgnored private var early: [CommandEnvelope] = []
    /// The commands carried out lately: the watch sends a command again until it hears back, so one may come twice.
    @ObservationIgnored private var seen = SeenCommands()
    @ObservationIgnored private var lastLiveAt = Date.distantPast
    @ObservationIgnored private var sentChaptersFor: (book: Book.ID, chapter: Int)?
    @ObservationIgnored private var chapterWindow: (book: Book.ID, chapter: Int, count: Int, entries: [ChapterEntry])?
    @ObservationIgnored private var lastSent: RemoteState?
    /// The "player on the watch" setting the watch was last told, sent beside the state.
    @ObservationIgnored private var sentKeepPlayer: Bool?
    @ObservationIgnored private var lastContext: (state: RemoteState, at: Date)?
    @ObservationIgnored private var sentCoverFor: Book.ID?
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var throttle = ComplicationThrottle()
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var speedTask: Task<Void, Never>?
    @ObservationIgnored private var observeToken = 0
    @ObservationIgnored private var covers: [CoverKey: CoverThumb] = [:]
    @ObservationIgnored private var coverOrder: [CoverKey] = []
    @ObservationIgnored private var coverInFlight: Set<CoverKey> = []
    #if os(iOS) || os(visionOS)
    /// iPhone's volume, which the watch draws as a level: the watch's crown turns it, and so do the phone's buttons.
    @ObservationIgnored private var volumeObservation: NSKeyValueObservation?
    #endif

    private static let maxCachedCovers = 24

    private struct Weak {
        weak var narrator: Narrator?
    }

    // MARK: Hooks

    /// Opens the connection as the app starts, before any view: a command from the watch may be what launched
    /// the app in the background.
    func activate() {
        #if os(iOS) || os(visionOS)
        guard Features.shared.isOn(.watchLink), !activated, WCSession.isSupported() else { return }
        activated = true
        WCSession.default.delegate = self
        WCSession.default.activate()
        #endif
    }

    /// Remembers the library and settings at launch, starting the link only when its feature is on.
    func configure(store: LibraryStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        if Features.shared.isOn(.watchLink) {
            start(store: store, settings: settings)
        }
    }

    /// Starts the link again when its feature is turned on in Settings.
    func resumeIfConfigured() {
        guard let store, let settings, Features.shared.isOn(.watchLink) else { return }
        start(store: store, settings: settings)
    }

    /// Gives the link the library and the settings; called once they are ready.
    func start(store: LibraryStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        guard Features.shared.isOn(.watchLink), !started else { return }
        started = true
        #if os(iOS) || os(visionOS)
        activate()
        guard WCSession.isSupported() else { return }
        observe()
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume) { _, _ in
            Task { @MainActor in WatchBridge.shared.schedulePush() }
        }
        heartbeat()
        let waiting = early
        early = []
        // Each was judged fresh by its window as it came; it waits no longer than the general limit.
        waiting.forEach { handle($0) }
        #if DEBUG
        listenDemoIfAsked()
        #endif
        #endif
    }

    /// Stops background heartbeats, pending pushes and watch commands when the feature is turned off.
    func stop() {
        guard started else {
            early.removeAll()
            return
        }
        started = false
        observeToken &+= 1
        heartbeatTask?.cancel()
        heartbeatTask = nil
        pushTask?.cancel()
        pushTask = nil
        speedTask?.cancel()
        speedTask = nil
        pendingListen = nil
        openRequest = nil
        early.removeAll()
        #if os(iOS) || os(visionOS)
        volumeObservation = nil
        #endif
    }

    /// Refreshes what the watch shows when the app locks or unlocks.
    func lockChanged() {
        #if os(iOS) || os(visionOS)
        guard started, Features.shared.isOn(.watchLink) else { return }
        push(force: true)
        #endif
    }

    /// A narrator was made for an open book.
    func track(_ narrator: Narrator) {
        narrators.removeAll { $0.narrator == nil }
        narrators.append(Weak(narrator: narrator))
        #if os(iOS) || os(visionOS)
        // Observation started before this narrator existed; watch it too.
        if started {
            observeToken &+= 1
            observe()
        }
        #endif
    }

    func openHandled() {
        openRequest = nil
    }

    /// The narrator the watch controls: the one reading, or else that of the book on screen.
    private var narrator: Narrator? {
        let alive = narrators.compactMap(\.narrator).filter { $0.model?.book != nil }
        return alive.first { $0.speaking } ?? alive.last { $0.model?.bookID == presented && presented != nil }
    }

    // MARK: State

    private func makeState() -> RemoteState {
        let locked = AppLock.isLocked
        let narrator = narrator
        if locked, !(narrator?.speaking ?? false) {
            return RemoteState(reading: nil, recent: [], look: look, sentAt: .now, sequence: sequence)
        }
        var reading: NowReading?
        if let narrator, let model = narrator.model, let book = model.book, let settings {
            let chapter = narrator.current?.chapter ?? model.chapter
            let title = model.chapters.indices.contains(chapter) ? model.chapters[chapter].title : model.chapterTitle
            let thumb = cover(of: book, height: 132)
            reading = NowReading(bookID: book.id, title: book.title, author: book.author, chapterTitle: title,
                                 chapter: chapter, chapterCount: model.chapters.count, progress: NowReading.rounded(model.playbackProgress),
                                 cover: thumb?.data, keyDark: thumb?.dark, keyLight: thumb?.light,
                                 speaking: narrator.speaking, paused: narrator.paused, speed: settings.speechSpeed,
                                 sleep: narrator.sleep?.nearestSetting ?? .off, sleepEnds: narrator.sleepEnds,
                                 // No sentence: no watch shows it, and with one each sentence read was a message
                                 // the watch had to take in and draw again.
                                 chapters: chapters(of: model, book: book.id, around: chapter),
                                 sleepTimer: narrator.sleep, sleepChaptersLeft: narrator.sleepChaptersLeft, sleepLast: settings.sleepLast,
                                 volume: Self.volume)
        }
        let recent: [RecentBook]
        if locked {
            recent = []
        } else {
            // The books to continue (`ContinueOffer`: only books in Reading, the one read last first), but the one
            // read aloud or open now.
            recent = ContinueOffer.books(store?.books ?? [])
                .filter { $0.id != reading?.bookID }
                .prefix(6)
                .map { book in
                    let thumb = cover(of: book, height: 60)
                    return RecentBook(id: book.id, title: book.title, author: book.author, progress: NowReading.rounded(book.progress),
                                      cover: thumb?.data, chapter: book.position?.chapter, keyDark: thumb?.dark, keyLight: thumb?.light)
                }
        }
        return RemoteState(reading: reading, recent: recent, look: look, sentAt: .now, sequence: sequence)
    }

    /// The chapter titles around the one being read, made again only when the chapter or the book changes.
    private func chapters(of model: ReaderModel, book: Book.ID, around chapter: Int) -> [ChapterEntry] {
        let count = model.chapters.count
        if let known = chapterWindow, known.book == book, known.chapter == chapter, known.count == count { return known.entries }
        let entries = ChapterEntry.window(titles: model.chapters.map(\.title), current: chapter)
        chapterWindow = (book, chapter, count, entries)
        return entries
    }

    /// The watch is dark like the system around it; the light face is for those who chose the light look in the app.
    private var look: WatchLook {
        settings?.appLook == .light ? .light : .dark
    }

    nonisolated private struct CoverKey: Hashable, Sendable {
        var book: Book.ID
        var height: Int
        var coverName: String?
        var coverPrint: UInt64?
        /// A synced book can name its cover before the file has arrived; the drawn stand-in made meanwhile is
        /// replaced once the file is there.
        var hasFile: Bool
        /// The book's own file gives the cover until the one the library names arrives (`StandInCovers`).
        var standIn: Bool
    }

    nonisolated private struct CoverThumb: Sendable {
        var data: Data?
        var dark: RGB
        var light: RGB
    }

    /// A small JPEG of a cover, its own picture or the one drawn for it, and the key colours taken from it.
    /// Prepared asynchronously off the main actor and cached in a bounded table so `makeState()` never blocks.
    private func cover(of book: Book, height: Int) -> CoverThumb? {
        #if os(iOS) || os(visionOS)
        let smallURL = store?.shownCoverURL(for: book, size: .small)
        let largeURL = store?.shownCoverURL(for: book, size: .large)
        let hasFile = [smallURL, largeURL].contains { $0.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
        let key = CoverKey(book: book.id, height: height, coverName: book.coverName, coverPrint: book.coverPrint,
                           hasFile: hasFile, standIn: largeURL != store?.coverURL(for: book, size: .large))
        if let known = covers[key] { return known }
        guard !coverInFlight.contains(key) else { return nil }
        coverInFlight.insert(key)
        let bookID = book.id
        let title = book.title
        let author = book.author
        let seed = book.coverSeed
        let untitled = book.untitled
        Task { @MainActor [weak self] in
            guard let self else { return }
            var thumb = await Task.detached(priority: .utility) {
                Self.prepareThumb(smallURL: smallURL, largeURL: largeURL, fallback: nil, height: height)
            }.value
            if thumb == nil {
                let width = CGFloat(height) * 2 / 3
                // The renderer never runs the cover's own lookup, so it gets the final mood, as on the shelf.
                let mood = await CoverMood.resolve(title)
                let renderer = ImageRenderer(content: GeneratedCover(title: title, author: author, seed: seed,
                                                                     showsText: false, untitled: untitled, mood: mood)
                    .frame(width: width, height: CGFloat(height)))
                renderer.scale = 1
                if let fallback = renderer.cgImage {
                    thumb = await Task.detached(priority: .utility) {
                        Self.prepareThumb(smallURL: nil, largeURL: nil, fallback: fallback, height: height)
                    }.value
                }
            }
            self.coverInFlight.remove(key)
            guard let thumb else { return }
            self.storeCover(thumb, for: key)
            if self.sentCoverFor == bookID { self.sentCoverFor = nil }
            self.schedulePushIfStarted()
        }
        return nil
        #else
        return nil
        #endif
    }

    private func storeCover(_ thumb: CoverThumb, for key: CoverKey) {
        if covers[key] == nil {
            coverOrder.append(key)
            while coverOrder.count > Self.maxCachedCovers {
                let oldest = coverOrder.removeFirst()
                covers.removeValue(forKey: oldest)
            }
        }
        covers[key] = thumb
    }

    #if os(iOS) || os(visionOS)
    nonisolated private static func prepareThumb(smallURL: URL?, largeURL: URL?, fallback: CGImage?, height: Int) -> CoverThumb? {
        var cgImage: CGImage?
        if let largeURL, let prepared = LibraryStore.preparedThumbnail(.small, ofCover: largeURL),
           let source = CGImageSourceCreateWithURL(prepared as CFURL, nil) {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else if let smallURL, let source = CGImageSourceCreateWithURL(smallURL as CFURL, nil) {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            cgImage = fallback
        }
        guard let cgImage, cgImage.height > 0 else { return nil }
        let scale = CGFloat(height) / CGFloat(cgImage.height)
        let width = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let keys = KeyColor.keys(fromAverage: average(of: scaled))
        let data = UIImage(cgImage: scaled).jpegData(compressionQuality: 0.6)
        return CoverThumb(data: data, dark: keys.dark, light: keys.light)
    }

    /// The cover's average colour, drawn into a single pixel.
    nonisolated private static func average(of cg: CGImage) -> RGB {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return RGB(red: 0.5, green: 0.5, blue: 0.5) }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return RGB(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
    }
    #endif

    // MARK: Sending

    /// iPhone's volume, 0...1; nil where the watch has no remote.
    private static var volume: Double? {
        #if os(iOS) || os(visionOS)
        Double(AVAudioSession.sharedInstance().outputVolume)
        #else
        nil
        #endif
    }

    #if os(iOS) || os(visionOS)
    /// Watches lightweight tokens for everything the state depends on and sends it when they change,
    /// avoiding disk `stat()` or cover work inside `withObservationTracking`.
    private func observe() {
        let token = observeToken
        withObservationTracking {
            _ = store?.books.count
            _ = store?.revision
            _ = settings?.speechSpeed
            _ = settings?.appLook
            _ = AppLock.shared?.locked
            let narrator = self.narrator
            _ = narrator?.speaking
            _ = narrator?.paused
            _ = narrator?.current
            _ = narrator?.sleep
            _ = narrator?.sleepEnds
            _ = narrator?.sleepChapters
            _ = settings?.sleepLast
            _ = settings?.keepPlayer
            _ = narrator?.model?.chapter
            _ = narrator?.model?.progress
            _ = narrator?.model?.chapters.count
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.started, self.observeToken == token else { return }
                self.schedulePush()
                self.observe()
            }
        }
    }

    private func schedulePush() {
        guard Features.shared.isOn(.watchLink), pushTask == nil else { return }
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pushTask = nil
            self.push()
        }
    }

    /// A closed book leaves no change to observe, a book asked for by the watch has to be started once it is
    /// open, an open watch app is told now and then that the phone is still here, and a play or pause the
    /// complications were made to wait for is sent. Every few seconds while the watch app is open or a book is
    /// on its way, less often otherwise.
    private func heartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.started, Features.shared.isOn(.watchLink) else { break }
                let session = WCSession.default
                let busy = self.pendingListen != nil || (session.activationState == .activated && session.isReachable)
                try? await Task.sleep(for: .seconds(busy ? 3 : 15))
                guard !Task.isCancelled, self.started, Features.shared.isOn(.watchLink) else { break }
                self.startPendingListen()
                guard session.activationState == .activated, session.isPaired else { continue }
                self.push()
                if let lastSent = self.lastSent { self.updateComplications(with: lastSent, now: .now) }
            }
        }
    }

    private func push(force: Bool = false) {
        guard Features.shared.isOn(.watchLink) else { return }
        let session = WCSession.default
        // Not asking whether the watch app is installed: a watch app installed on its own is reported late.
        guard session.activationState == .activated, session.isPaired else { return }
        var state = makeState()
        let now = Date.now
        // An open watch app takes a state that is not repeated for a while as a sign the phone app has gone.
        let keepAlive = session.isReachable && now.timeIntervalSince(lastLiveAt) >= Freshness.keepAlive
        let keepPlayer = settings?.keepPlayer ?? true
        if !force, !keepAlive, let lastSent, state.sameContent(as: lastSent), sentKeepPlayer == keepPlayer { return }
        sentKeepPlayer = keepPlayer
        sequence += 1
        state.sequence = sequence
        lastSent = state

        if session.isReachable {
            // A live message carries the cover only when the book is new to the watch, and the chapter list only
            // when the chapter is.
            var live = state.reading?.bookID == sentCoverFor ? state.light : state
            if let reading = state.reading, let sent = sentChaptersFor, sent.book == reading.bookID, sent.chapter == reading.chapter {
                live.reading?.chapters = nil
            }
            session.sendMessage(outgoing(live), replyHandler: nil, errorHandler: nil)
            sentCoverFor = state.reading?.bookID
            sentChaptersFor = state.reading.map { ($0.bookID, $0.chapter) }
            lastLiveAt = now
        }
        // The context is the state the watch finds when it wakes. A new sentence or a little progress alone does
        // not need it at once.
        let onlyLive = lastContext.map { state.sameExceptLiveDetails(as: $0.state) } ?? false
        if force || !onlyLive || now.timeIntervalSince(lastContext?.at ?? .distantPast) > 20 {
            try? session.updateApplicationContext(outgoing(state))
            lastContext = (state, now)
        }
        updateComplications(with: state, now: now)
    }

    /// A state as it travels, with how long the watch waits for an answer to a command and whether it keeps the
    /// player at hand beside it.
    private func outgoing(_ state: RemoteState) -> [String: Any] {
        let payload = RemoteCodec.withCommandWindow(RemoteCodec.fitting(state), settings?.watchCommandWindow ?? CommandWindow.standard)
        return RemoteCodec.withKeepPlayer(payload, settings?.keepPlayer ?? true)
    }

    /// The complications are updated only for changes worth their small daily budget. When the budget is spent,
    /// the state goes in the ordinary queue, and the watch draws them again when it takes it in.
    private func updateComplications(with state: RemoteState, now: Date) {
        let session = WCSession.default
        guard session.isComplicationEnabled, throttle.shouldUpdate(.init(state.reading), now: now) else { return }
        if session.remainingComplicationUserInfoTransfers > 0 {
            session.transferCurrentComplicationUserInfo(RemoteCodec.fitting(state))
        } else {
            session.transferUserInfo(RemoteCodec.fitting(state.light))
        }
    }
    #endif

    private func schedulePushIfStarted() {
        #if os(iOS) || os(visionOS)
        if started { schedulePush() }
        #endif
    }

    #if DEBUG && os(iOS)
    /// Timed inputs for background playback tests, routed through the same handlers as incoming commands.
    private(set) var playbackTestTrace = ""
    @ObservationIgnored private var playbackTestStarted = false

    private enum TestInput: String {
        case mediaPlay, mediaPause, watchPause, watchPlay, watchSleep15, watchSleep30, watchSleepOff
    }

    func startPlaybackScript(model: ReaderModel, settings: AppSettings) {
        guard UITestMode.isOn || StandMode.isOn, !playbackTestStarted,
              let script = CommandLine.value(after: "-testPlaybackScript") else { return }
        var steps: [(seconds: Double, input: TestInput)] = []
        for entry in script.split(separator: ",") {
            let fields = entry.split(separator: ":")
            guard fields.count == 2, let seconds = Double(fields[0]), seconds.isFinite, seconds >= 0,
                  seconds >= (steps.last?.seconds ?? 0), let input = TestInput(rawValue: String(fields[1])) else { return }
            steps.append((seconds, input))
        }
        playbackTestStarted = true
        // UI test readers have their own settings and do not activate a paired watch's session.
        if UITestMode.isOn { self.settings = settings }
        let start = ContinuousClock.now
        Task { [weak model] in
            for step in steps {
                try? await Task.sleep(until: start + .seconds(step.seconds), clock: .continuous)
                guard let model else { return }
                switch step.input {
                case .mediaPlay: MediaKeys.shared.handle(.play)
                case .mediaPause: MediaKeys.shared.handle(.pause)
                case .watchPlay, .watchPause: handle(CommandEnvelope(.togglePlay))
                case .watchSleep15: handle(CommandEnvelope(.sleepTimer(for: .minutes(15))))
                case .watchSleep30: handle(CommandEnvelope(.sleepTimer(for: .minutes(30))))
                case .watchSleepOff: handle(CommandEnvelope(.sleepTimer(for: nil)))
                }
                let narrator = model.narrator
                let phase = UIApplication.shared.applicationState == .background ? "background" : "foreground"
                let state = narrator.paused ? "paused" : narrator.speaking ? "playing" : "idle"
                let position = model.book?.position
                let place = "\(position?.chapter ?? -1):\(position?.block ?? -1):\(position?.offset ?? -1)"
                let cpuSeconds = Double(clock()) / Double(CLOCKS_PER_SEC)
                let row = [step.input.rawValue, phase, state, String(narrator.sleep?.minutes ?? 0), place,
                           String(narrator.finishedPiecesForTests), String(ProcessInfo.processInfo.systemUptime),
                           String(cpuSeconds)].joined(separator: "|")
                playbackTestTrace += row + "\n"
            }
        }
    }
    #endif

    // MARK: Commands

    private var snapshot: PlaybackSnapshot {
        guard let narrator, let model = narrator.model else {
            return PlaybackSnapshot(hasBook: false, speaking: false, paused: false, chapter: 0, chapterCount: 0,
                                    atChapterStart: false, speed: settings?.speechSpeed ?? 1)
        }
        let current = narrator.current
        return PlaybackSnapshot(hasBook: !model.chapters.isEmpty, speaking: narrator.speaking, paused: narrator.paused,
                                chapter: current?.chapter ?? model.chapter, chapterCount: model.chapters.count,
                                atChapterStart: current.map { $0.block == 0 && $0.offset == 0 } ?? false,
                                speed: settings?.speechSpeed ?? 1)
    }

    /// `window` is how long the watch waits for the answer, sent beside the command; nil from a watch from before
    /// and for a command made here.
    fileprivate func handle(_ envelope: CommandEnvelope, window: TimeInterval? = nil) {
        guard Features.shared.isOn(.watchLink) else { return }
        // Judged as it arrives, before it may wait for the library: the watch counts its window from sending it.
        // A refresh is not followed by the watch, so the window does not apply to it.
        let maxAge = envelope.command == .refresh ? CommandEnvelope.maxAge : CommandWindow.phoneMaxAge(window)
        guard envelope.isFresh(maxAge: maxAge) else { return }
        guard let settings else {
            early.append(envelope)
            return
        }
        defer { if envelope.command != .refresh { answer() } }
        // A command sent again because its answer was late is carried out once: a pause is never undone by its repeat.
        guard envelope.command == .refresh || seen.firstTime(envelope.id) else { return }
        let locked = AppLock.isLocked
        let action = CommandMapper.action(for: envelope.command, in: snapshot)
        let narrator = narrator
        switch action {
        case .startHere:
            guard !locked else { break }
            if let narrator { startHere(narrator) }
        case .togglePause:
            narrator?.togglePause()
        case .skipSentence(let direction):
            guard let narrator else { break }
            Task { await narrator.skip(direction, settings: settings) }
        case .startChapter(let chapter):
            guard let narrator, !locked || narrator.speaking else { break }
            narrator.model?.startListening(chapter: chapter, settings: settings)
        case .setSpeed(let speed):
            settings.speechSpeed = speed
            // The crown turns in small steps; the voice starts its sentence again once it settles.
            speedTask?.cancel()
            speedTask = Task {
                try? await Task.sleep(for: .milliseconds(700))
                // A paused voice keeps its pause; the new speed is used when it goes on.
                guard !Task.isCancelled, let narrator = self.narrator, narrator.speaking, !narrator.paused else { return }
                await narrator.restart(settings: settings)
            }
        case .setSleep(let choice):
            narrator?.setSleep(choice, settings: settings)
        case .setVolume(let level):
            setVolume(level)
        case .openAndListen(let id):
            if let narrator, narrator.model?.bookID == id {
                if !narrator.speaking {
                    guard !locked else { break }
                    startHere(narrator)
                } else if narrator.paused {
                    narrator.togglePause()
                }
            } else if !locked, store?.book(id) != nil {
                pendingListen = (id, .now.addingTimeInterval(20), .now, false)
                openRequest = id
            }
        case .sendState:
            #if os(iOS) || os(visionOS)
            push(force: true)
            #endif
        case .none:
            break
        }
    }

    /// The level iPhone reaches comes back to the watch with the state: the volume's observer pushes it, and so does
    /// the command's answer. Only iPhone sets it.
    private func setVolume(_ level: Double) {
        #if os(iOS)
        SystemVolume.set(level)
        #endif
    }

    /// Every command is answered with the state a moment later, changed or not, so a guess the watch showed for
    /// a command that did nothing goes away.
    private func answer() {
        #if os(iOS) || os(visionOS)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            push(force: true)
        }
        #endif
    }

    /// Reads aloud from the first sentence on the screen, as "Listen from here" does.
    private func startHere(_ narrator: Narrator) {
        guard !AppLock.isLocked, let model = narrator.model, let settings else { return }
        model.startListeningFromScreen(settings: settings)
    }

    private func startPendingListen() {
        guard !AppLock.isLocked else {
            pendingListen = nil
            return
        }
        guard let pending = pendingListen else { return }
        guard pending.until > .now else {
            pendingListen = nil
            return
        }
        guard let narrator = narrators.compactMap(\.narrator).last(where: { $0.model?.bookID == pending.id }),
              let model = narrator.model, !model.chapters.isEmpty, !model.blocks.isEmpty else {
            // The shelf could not open it then (a book was on its way to or from the reader): asked once more.
            if !pending.reissued, presented != pending.id, openRequest == nil, Date.now.timeIntervalSince(pending.asked) > 4 {
                pendingListen?.reissued = true
                openRequest = pending.id
            }
            return
        }
        pendingListen = nil
        if !narrator.speaking { startHere(narrator) }
    }

    #if DEBUG && (os(iOS) || os(visionOS))
    /// `-listenDemo` opens the text book read last and reads it aloud, as if the watch had asked: for screenshots.
    private func listenDemoIfAsked() {
        guard ProcessInfo.processInfo.arguments.contains("-listenDemo") else { return }
        Task {
            for _ in 0..<40 {
                let text = store?.books.filter { $0.status == .reading && !$0.files.isEmpty && $0.files.allSatisfy { !$0.format.isPaged } }
                if let book = text?.max(by: { ($0.lastRead ?? $0.added) < ($1.lastRead ?? $1.added) }) {
                    try? await Task.sleep(for: .seconds(1))
                    handle(CommandEnvelope(.listen(book.id)))
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
    #endif
}

#if os(iOS) || os(visionOS)
extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.push(force: true) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The user switched to another watch: the session is started again for it.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.push(force: true) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in
            self.sentCoverFor = nil
            self.push(force: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let envelope = RemoteCodec.command(from: message) else { return }
        let window = RemoteCodec.commandWindow(from: message)
        Task { @MainActor in self.handle(envelope, window: window) }
    }

    /// A command the watch waits to hear about: answered with its id at once, so the watch stops sending it again;
    /// the state that shows what it did follows.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let envelope = RemoteCodec.command(from: message) else {
            replyHandler([:])
            return
        }
        replyHandler(RemoteCodec.ack(envelope.id))
        let window = RemoteCodec.commandWindow(from: message)
        Task { @MainActor in self.handle(envelope, window: window) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let envelope = RemoteCodec.command(from: userInfo) else { return }
        let window = RemoteCodec.commandWindow(from: userInfo)
        Task { @MainActor in self.handle(envelope, window: window) }
    }
}
#endif

#if os(iOS)
/// Sets iPhone's output volume the one way iOS lets an app: through the slider of a system volume view in the app's
/// window. The view is made once and kept off screen and all but transparent; while it is in the window the system
/// does not show its own volume banner for a change made through it. Without a window (the app started in the
/// background by the watch) nothing is set, and the watch shows iPhone's own level again once its command's window
/// is over.
@MainActor
enum SystemVolume {
    private static var view: MPVolumeView?

    /// The level waiting for a slider just put in a window; a later set replaces it, so the newest level wins.
    private static var waiting: Double?

    static func set(_ level: Double) {
        guard let window = window else { return }
        let view = Self.view ?? made()
        Self.view = view
        guard view.window !== window || waiting != nil else {
            apply(level, to: view)
            return
        }
        if view.window !== window { window.addSubview(view) }
        // A slider just put in a window takes no value until it is laid out there.
        let first = waiting == nil
        waiting = level
        guard first else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard let level = waiting else { return }
            waiting = nil
            apply(level, to: view)
        }
    }

    private static func apply(_ level: Double, to view: MPVolumeView) {
        guard let slider = view.subviews.lazy.compactMap({ $0 as? UISlider }).first else { return }
        slider.setValue(Float(min(max(level, 0), 1)), animated: false)
        slider.sendActions(for: .valueChanged)
    }

    private static func made() -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 100, height: 40))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    private static var window: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }
}
#endif
