import Foundation

/// What the Live Activity of a book read aloud shows and changes while the voice reads: everything but the book,
/// which the activity names once. Nothing here is stored or synced; it lives only while the activity does.
public struct ListeningActivityContent: Codable, Hashable, Sendable {
    public var chapterTitle: String
    public var chapter: Int
    public var chapterCount: Int
    /// Progress through the whole book, 0...1.
    public var progress: Double
    public var paused: Bool
    /// When a sleep timer that counts minutes stops the voice.
    public var sleepEnds: Date?
    /// For a timer that counts chapters, the chapters left.
    public var sleepChaptersLeft: Int?
    /// The key colour of the cover, for the dark look the activity has on the watch and in the Dynamic Island.
    public var key: RGB?

    public init(chapterTitle: String, chapter: Int, chapterCount: Int, progress: Double, paused: Bool,
                sleepEnds: Date? = nil, sleepChaptersLeft: Int? = nil, key: RGB? = nil) {
        self.chapterTitle = chapterTitle
        self.chapter = chapter
        self.chapterCount = chapterCount
        self.progress = progress
        self.paused = paused
        self.sleepEnds = sleepEnds
        self.sleepChaptersLeft = sleepChaptersLeft
        self.key = key
    }

    public init(_ reading: NowReading) {
        self.init(chapterTitle: reading.chapterTitle, chapter: reading.chapter, chapterCount: reading.chapterCount,
                  progress: NowReading.rounded(reading.progress), paused: reading.paused, sleepEnds: reading.sleepEnds,
                  sleepChaptersLeft: reading.sleepChaptersLeft, key: reading.keyDark)
    }

    /// The same as `other` but for progress smaller than `step`: not worth an update of its own.
    public func sameExceptSmallProgress(as other: ListeningActivityContent, step: Double = 0.01) -> Bool {
        var a = self
        if abs(a.progress - other.progress) < step { a.progress = other.progress }
        return a == other
    }
}

/// What to do with the Live Activity of the book read aloud.
public enum ListeningActivityStep: Equatable, Sendable {
    case none
    case start
    case update
    /// Another book is read: the activity of the last one ends and one for this one starts.
    case restart
    case end
}

/// Decides the Live Activity's next step from what the voice is doing. The activity lives while a book is read
/// aloud, paused or not, and the setting is on; it ends the moment either stops.
public enum ListeningActivityPlan {
    public static func step(enabled: Bool, running: (book: UUID, content: ListeningActivityContent)?,
                            reading: NowReading?) -> ListeningActivityStep {
        guard enabled, let reading, reading.speaking else { return running == nil ? .none : .end }
        guard let running else { return .start }
        if running.book != reading.bookID { return .restart }
        return ListeningActivityContent(reading).sameExceptSmallProgress(as: running.content) ? .none : .update
    }
}

/// How much the watch's Smart Stack should want the reading widget: high while the voice reads, so the player
/// stays at hand; a little while it is paused; nothing otherwise, or when the reader turned it off on the phone.
public enum ListeningRelevance {
    public static func score(_ reading: NowReading?, keepPlayer: Bool) -> Float {
        guard keepPlayer, let reading, reading.speaking else { return 0 }
        return reading.paused ? 0.3 : 1
    }
}

/// Where the phone's widgets and the watch app keep what the phone said about keeping the player on the watch,
/// and the phone's own widgets find the book.
public extension SharedContainer {
    /// The phone's reading for its own widgets, in its own App Group (the watch's is on the watch).
    static let phoneStateKey = "phone.state"
    /// True or false: the phone's setting "Player on the Lock Screen and watch". A phone that never sent it means on.
    static let keepPlayerKey = "keepPlayer"

    static func keepPlayer(in defaults: UserDefaults?) -> Bool {
        defaults?.object(forKey: keepPlayerKey) as? Bool ?? true
    }

    static func savePhone(_ state: RemoteState, to defaults: UserDefaults) {
        var state = state
        state.recent = []
        guard let data = RemoteCodec.data(state) else { return }
        defaults.set(data, forKey: phoneStateKey)
    }

    static func loadPhone(from defaults: UserDefaults) -> RemoteState? {
        guard let data = defaults.data(forKey: phoneStateKey) else { return nil }
        return RemoteCodec.state(from: data)
    }

    /// A widget's button found no voice in the app (the app had ended): the kept reading no longer says a voice
    /// reads, so the widgets stop offering Play and Pause. True when something changed.
    @discardableResult
    static func silencePhone(in defaults: UserDefaults) -> Bool {
        guard var state = loadPhone(from: defaults), var reading = state.reading, reading.speaking else { return false }
        reading.speaking = false
        reading.paused = false
        reading.sleepEnds = nil
        reading.sleep = .off
        reading.sleepTimer = nil
        reading.sleepChaptersLeft = nil
        state.reading = reading
        savePhone(state, to: defaults)
        return true
    }
}

public extension RemoteCodec {
    /// Beside the state, outside its JSON: whether the watch keeps the player at hand while the voice reads. A
    /// watch from before ignores the key.
    static let keepPlayerKey = SharedContainer.keepPlayerKey

    static func withKeepPlayer(_ payload: [String: Any], _ keep: Bool) -> [String: Any] {
        guard !payload.isEmpty else { return payload }
        var payload = payload
        payload[keepPlayerKey] = keep
        return payload
    }

    /// The setting a state payload carries; nil from a phone that sends none.
    static func keepPlayer(from payload: [String: Any]) -> Bool? {
        guard payload[versionKey] as? Int == version else { return nil }
        return payload[keepPlayerKey] as? Bool
    }
}

/// The link a phone widget opens the app with: the book to open.
public enum WidgetLink {
    public static let scheme = "justreadlisten"
    static let openHost = "open"

    public static func open(_ book: UUID) -> URL {
        URL(string: "\(scheme)://\(openHost)/\(book.uuidString)")!
    }

    /// The book a widget's link asks to open; nil for any other link, such as a file.
    public static func book(from url: URL) -> UUID? {
        guard url.scheme == scheme, url.host() == openHost else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}

public extension SleepChoice {
    /// The sleep timer after `current` when a widget's button is tapped again and again: the choices every list
    /// offers, in their order, then off. A timer that is not among them goes off.
    static func next(after current: SleepChoice?, custom: SleepChoice?) -> SleepChoice? {
        let offered = offered(custom: custom)
        guard let current = current?.clamped else { return offered.first }
        guard let index = offered.firstIndex(of: current) else { return nil }
        return offered.indices.contains(index + 1) ? offered[index + 1] : nil
    }
}
