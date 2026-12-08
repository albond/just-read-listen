#if os(iOS)
import ActivityKit
import ImageIO
import Library
import MediaPlayer
import Observation
import ReaderCore
import UIKit
import WatchLink
import WidgetKit

/// The phone's widgets and the Live Activity of the book read aloud. It writes what the widgets show (the book
/// being read or read last, and what its voice is doing) to the App Group and asks them to draw again for changes
/// worth it; while a voice reads and the setting is on, it keeps a Live Activity, which the system also shows in
/// the watch's Smart Stack. It carries out the widgets' Play, Pause and sleep timer buttons.
@Observable
final class ListeningPresence {
    static let shared = ListeningPresence()

    @ObservationIgnored private var store: LibraryStore?
    @ObservationIgnored private var settings: AppSettings?
    @ObservationIgnored private var narrators: [Weak] = []
    @ObservationIgnored private var observeToken = 0
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var lastWritten: RemoteState?
    /// The Live Activity shown now: its id, its book and what it shows.
    @ObservationIgnored private var activity: (id: String, book: UUID, content: ListeningActivityContent)?
    @ObservationIgnored private var covers: [Book.ID: Cover] = [:]
    @ObservationIgnored private var coverInFlight: Set<Book.ID> = []
    @ObservationIgnored private let defaults = SharedContainer.defaults()

    private struct Weak {
        weak var narrator: Narrator?
    }

    nonisolated private struct Cover: Sendable {
        var data: Data?
        var key: RGB
    }

    /// The height in pixels of the cover the widgets get: enough for the largest place they draw it.
    nonisolated private static let coverHeight: CGFloat = 300

    /// Starts once the library and the settings are ready. A Live Activity left from before (the app ended while a
    /// voice read) is taken over, and ends at once when nothing reads now.
    func configure(store: LibraryStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        if activity == nil, let left = Activity<ListeningActivityAttributes>.activities.first {
            activity = (left.id, left.attributes.bookID, left.content.state)
        }
        observe()
        write()
    }

    /// A narrator was made for an open book.
    func track(_ narrator: Narrator) {
        narrators.removeAll { $0.narrator == nil }
        narrators.append(Weak(narrator: narrator))
        scheduleWrite()
        // Observation started before this narrator existed; watch it too.
        guard store != nil else { return }
        observeToken &+= 1
        observe()
    }

    /// The narrator that is reading, or else the one of the book opened last.
    private var narrator: Narrator? {
        let alive = narrators.compactMap(\.narrator).filter { $0.model?.book != nil }
        return alive.first { $0.speaking } ?? alive.last
    }

    // MARK: Buttons

    /// The widgets' and the Live Activity's Play or Pause: as the media keys do it.
    func togglePlayback() {
        guard MediaKeys.shared.handle(.togglePlayPause) != .success else { return }
        // No book is open to play (the app was started for the button): the widgets stop showing a voice.
        // A Live Activity left from before (the app was started for the button, not on screen) ends with it.
        guard narrators.compactMap(\.narrator).isEmpty else { return }
        if let defaults, SharedContainer.silencePhone(in: defaults) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        activity = nil
        Task.detached { await Self.endAll() }
    }

    /// The widgets' sleep timer button: the next of the offered choices, then off.
    func cycleSleep() {
        guard let narrator = narrators.compactMap(\.narrator).first(where: \.speaking), let settings else { return }
        narrator.setSleep(SleepChoice.next(after: narrator.sleep, custom: settings.sleepLast), settings: settings)
    }

    // MARK: State

    private func makeState() -> RemoteState {
        guard let store, let settings else { return RemoteState(reading: nil) }
        let narrator = narrator
        if let narrator, let model = narrator.model, let book = model.book, narrator.speaking || !settings.lockEnabled {
            let chapter = narrator.current?.chapter ?? model.chapter
            let title = model.chapters.indices.contains(chapter) ? model.chapters[chapter].title : model.chapterTitle
            let cover = cover(of: book)
            let reading = NowReading(bookID: book.id, title: book.title, author: book.author, chapterTitle: title,
                                     chapter: chapter, chapterCount: model.chapters.count,
                                     progress: NowReading.rounded(model.playbackProgress), cover: cover?.data, keyDark: cover?.key,
                                     speaking: narrator.speaking, paused: narrator.paused, speed: settings.speechSpeed,
                                     sleep: narrator.sleep?.nearestSetting ?? .off, sleepEnds: narrator.sleepEnds,
                                     sleepTimer: narrator.sleep, sleepChaptersLeft: narrator.sleepChaptersLeft)
            return RemoteState(reading: reading)
        }
        // Nothing open: the book to continue (`ContinueOffer`: the book in Reading read last), none when no book is
        // in Reading. A status change, here or synced, changes the state and so draws the widgets again. A library
        // behind a lock shows none.
        guard !settings.lockEnabled, let book = ContinueOffer.book(in: store.books) else {
            return RemoteState(reading: nil)
        }
        let cover = cover(of: book)
        let reading = NowReading(bookID: book.id, title: book.title, author: book.author,
                                 chapterTitle: book.position.map(book.shownChapterTitle(of:)) ?? "", chapter: book.position?.chapter ?? 0,
                                 chapterCount: 0, progress: NowReading.rounded(book.progress), cover: cover?.data,
                                 keyDark: cover?.key)
        return RemoteState(reading: reading)
    }

    /// The cover for the widgets, made off the main actor the first time it is asked for; nil until it is ready.
    private func cover(of book: Book) -> Cover? {
        if let known = covers[book.id] { return known }
        guard !coverInFlight.contains(book.id), let url = store?.shownCoverURL(for: book, size: .large) else { return nil }
        coverInFlight.insert(book.id)
        let id = book.id
        Task { [weak self] in
            let cover = await Task.detached(priority: .utility) { Self.prepareCover(url) }.value
            guard let self else { return }
            self.coverInFlight.remove(id)
            // Only the books the widgets show are kept: one or two.
            if self.covers.count > 4 { self.covers.removeAll() }
            self.covers[id] = cover ?? Cover(data: nil, key: KeyColor.defaultDark)
            self.scheduleWrite()
        }
        return nil
    }

    nonisolated private static func prepareCover(_ url: URL) -> Cover? {
        let source = LibraryStore.preparedThumbnail(.small, ofCover: url).flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            ?? CGImageSourceCreateWithURL(url as CFURL, nil)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: coverHeight,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        if let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let average = RGB(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
        return Cover(data: UIImage(cgImage: image).jpegData(compressionQuality: 0.7), key: KeyColor.keys(fromAverage: average).dark)
    }

    // MARK: Writing

    private func observe() {
        let token = observeToken
        withObservationTracking {
            _ = store?.books.count
            _ = store?.revision
            _ = settings?.keepPlayer
            _ = settings?.lockEnabled
            let narrator = self.narrator
            _ = narrator?.speaking
            _ = narrator?.paused
            _ = narrator?.sleep
            _ = narrator?.sleepEnds
            _ = narrator?.sleepChapters
            _ = narrator?.current?.chapter
            _ = narrator?.model?.chapter
            _ = narrator?.model?.progress
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observeToken == token else { return }
                self.scheduleWrite()
                self.observe()
            }
        }
    }

    private func scheduleWrite() {
        guard store != nil, writeTask == nil else { return }
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.writeTask = nil
            self.write()
        }
    }

    /// Writes the state for the widgets and asks them to draw again when it changed in a way they show; then
    /// brings the Live Activity in line.
    private func write() {
        let state = makeState()
        if let defaults, lastWritten.map({ !state.sameExceptLiveDetails(as: $0) }) ?? true {
            SharedContainer.savePhone(state, to: defaults)
            lastWritten = state
            WidgetCenter.shared.reloadAllTimelines()
        }
        updateActivity(state.reading)
    }

    private func updateActivity(_ reading: NowReading?) {
        let enabled = (settings?.keepPlayer ?? true) && ActivityAuthorizationInfo().areActivitiesEnabled
        let running = activity.map { (book: $0.book, content: $0.content) }
        switch ListeningActivityPlan.step(enabled: enabled, running: running, reading: reading) {
        case .none:
            return
        case .end:
            endActivity()
        case .update:
            guard let reading, let id = activity?.id else { return }
            let content = ListeningActivityContent(reading)
            activity?.content = content
            Task.detached { await Self.update(id, to: content) }
        case .start, .restart:
            endActivity()
            guard let reading else { return }
            let content = ListeningActivityContent(reading)
            let attributes = ListeningActivityAttributes(bookID: reading.bookID, title: reading.title, author: reading.author)
            // Starting needs the app in front; from the background (a watch's command) it waits for the next change.
            if let started = try? Activity.request(attributes: attributes, content: Self.content(content)) {
                activity = (started.id, reading.bookID, content)
            }
        }
    }

    private func endActivity() {
        guard let id = activity?.id else { return }
        activity = nil
        Task.detached { await Self.end(id) }
    }

    /// The activity is found again by its id where it is changed: the system's object is not sent between actors.
    nonisolated private static func update(_ id: String, to content: ListeningActivityContent) async {
        for activity in Activity<ListeningActivityAttributes>.activities where activity.id == id {
            await activity.update(Self.content(content))
        }
    }

    nonisolated private static func endAll() async {
        for activity in Activity<ListeningActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    nonisolated private static func end(_ id: String) async {
        for activity in Activity<ListeningActivityAttributes>.activities where activity.id == id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// The activity's content, ranked above other activities while the voice reads.
    nonisolated private static func content(_ content: ListeningActivityContent) -> ActivityContent<ListeningActivityContent> {
        ActivityContent(state: content, staleDate: nil, relevanceScore: content.paused ? 50 : 100)
    }
}
#endif
