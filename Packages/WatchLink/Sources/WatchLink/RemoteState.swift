import Foundation

/// The sleep timer's earlier choices, which every phone and watch knows. A timer of other minutes or chapters goes
/// as the nearest of these with `SleepChoice` beside it (see `NowReading.sleepTimer`).
public enum SleepSetting: String, Codable, CaseIterable, Sendable, Identifiable {
    case off, quarter, half, chapter

    public var id: String { rawValue }

    /// Minutes for the timers that count time, nil for the others.
    public var minutes: Int? {
        switch self {
        case .quarter: 15
        case .half: 30
        case .off, .chapter: nil
        }
    }
}

/// How the watch draws itself: the concept has a dark and a light face, taken from the phone's look.
public enum WatchLook: String, Codable, Sendable {
    case dark, light
}

/// A colour sent as its red, green and blue parts, 0...1.
public struct RGB: Codable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// The book being read on the phone and what its voice is doing.
public struct NowReading: Codable, Hashable, Sendable {
    public var bookID: UUID
    public var title: String
    public var author: String
    /// The chapter being read or shown, and where it is among the chapters.
    public var chapterTitle: String
    public var chapter: Int
    public var chapterCount: Int
    /// Progress through the whole book, 0...1.
    public var progress: Double
    /// A small JPEG of the cover. Live messages leave it out; the watch keeps the one it has for the same book.
    public var cover: Data?
    /// The key colour taken from the cover, one for each look.
    public var keyDark: RGB?
    public var keyLight: RGB?
    /// True from "Listen from here" until the reading is stopped, paused or not.
    public var speaking: Bool
    public var paused: Bool
    public var speed: Double
    /// The sleep timer as an earlier watch understands it; `sleepTimer` says it exactly.
    public var sleep: SleepSetting
    /// When a sleep timer that counts minutes stops the voice.
    public var sleepEnds: Date?
    /// The sleep timer that is set, nil when none is. A phone from before sends none: `sleepChoice` then reads `sleep`.
    public var sleepTimer: SleepChoice?
    /// For a timer that counts chapters, the chapters left, the one being read counted in.
    public var sleepChaptersLeft: Int?
    /// The last custom sleep timer (not 15 or 30 minutes or the end of the chapter), offered after the presets. An
    /// earlier phone sends its last choice of any kind here; the presets are not offered twice.
    public var sleepLast: SleepChoice?
    /// The sentence being read, cut short.
    public var sentence: String
    /// The titles of the chapters around the one being read, for the chapter list. Nil from a phone that sends
    /// none; a book with thousands of chapters sends only a window of them.
    public var chapters: [ChapterEntry]?
    /// iPhone's volume, 0...1, which the watch draws as a level beside the system's volume control. Nil from a
    /// phone that sends none.
    public var volume: Double?

    public init(bookID: UUID, title: String, author: String, chapterTitle: String, chapter: Int, chapterCount: Int,
                progress: Double, cover: Data? = nil, keyDark: RGB? = nil, keyLight: RGB? = nil, speaking: Bool = false,
                paused: Bool = false, speed: Double = 1, sleep: SleepSetting = .off, sleepEnds: Date? = nil, sentence: String = "",
                chapters: [ChapterEntry]? = nil, sleepTimer: SleepChoice? = nil, sleepChaptersLeft: Int? = nil,
                sleepLast: SleepChoice? = nil, volume: Double? = nil) {
        self.bookID = bookID
        self.title = title
        self.author = author
        self.chapterTitle = chapterTitle
        self.chapter = chapter
        self.chapterCount = chapterCount
        self.progress = progress
        self.cover = cover
        self.keyDark = keyDark
        self.keyLight = keyLight
        self.speaking = speaking
        self.paused = paused
        self.speed = speed
        self.sleep = sleep
        self.sleepEnds = sleepEnds
        self.sentence = sentence
        self.chapters = chapters
        self.sleepTimer = sleepTimer
        self.sleepChaptersLeft = sleepChaptersLeft
        self.sleepLast = sleepLast
        self.volume = volume
    }

    /// Decoded field by field so that what came later is optional and never spoils the rest: a sleep timer of a
    /// kind this build does not know is read as none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookID = try c.decode(UUID.self, forKey: .bookID)
        title = try c.decode(String.self, forKey: .title)
        author = try c.decode(String.self, forKey: .author)
        chapterTitle = try c.decode(String.self, forKey: .chapterTitle)
        chapter = try c.decode(Int.self, forKey: .chapter)
        chapterCount = try c.decode(Int.self, forKey: .chapterCount)
        progress = try c.decode(Double.self, forKey: .progress)
        cover = try c.decodeIfPresent(Data.self, forKey: .cover)
        keyDark = try c.decodeIfPresent(RGB.self, forKey: .keyDark)
        keyLight = try c.decodeIfPresent(RGB.self, forKey: .keyLight)
        speaking = try c.decode(Bool.self, forKey: .speaking)
        paused = try c.decode(Bool.self, forKey: .paused)
        speed = try c.decode(Double.self, forKey: .speed)
        sleep = try c.decode(SleepSetting.self, forKey: .sleep)
        sleepEnds = try c.decodeIfPresent(Date.self, forKey: .sleepEnds)
        sentence = try c.decode(String.self, forKey: .sentence)
        chapters = try c.decodeIfPresent([ChapterEntry].self, forKey: .chapters)
        sleepTimer = try? c.decodeIfPresent(SleepChoice.self, forKey: .sleepTimer)
        sleepChaptersLeft = try? c.decodeIfPresent(Int.self, forKey: .sleepChaptersLeft)
        sleepLast = try? c.decodeIfPresent(SleepChoice.self, forKey: .sleepLast)
        volume = try? c.decodeIfPresent(Double.self, forKey: .volume)
    }

    /// The sleep timer that is set, from a phone of any age.
    public var sleepChoice: SleepChoice? {
        sleepTimer ?? SleepChoice(sleep)
    }

    /// Sets the sleep timer as the phone will once it has the command: the watch shows it at once.
    public mutating func setSleep(_ choice: SleepChoice?, now: Date = .now) {
        let choice = choice?.clamped
        sleepTimer = choice
        sleep = choice?.nearestSetting ?? .off
        sleepEnds = choice?.minutes.map { now.addingTimeInterval(Double($0) * 60) }
        sleepChaptersLeft = choice?.chapters
        if let choice { sleepLast = SleepChoice.custom(after: choice, was: sleepLast) }
    }

    /// The voice is reading right now.
    public var playing: Bool { speaking && !paused }

    /// Progress kept to a tenth of a percent: finer steps are not drawn on the watch, and each one would be
    /// another message.
    public static func rounded(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        return (min(max(progress, 0), 1) * 1000).rounded() / 1000
    }
}

/// A chapter in the watch's chapter list.
public struct ChapterEntry: Codable, Hashable, Sendable, Identifiable {
    public var index: Int
    public var title: String

    public var id: Int { index }

    public init(index: Int, title: String) {
        self.index = index
        self.title = title
    }

    /// The chapters around `current`: a few before it and more after, as the list shows them.
    public static func window(titles: [String], current: Int, before: Int = 12, after: Int = 36, titleLimit: Int = 60) -> [ChapterEntry] {
        guard !titles.isEmpty else { return [] }
        let current = min(max(current, 0), titles.count - 1)
        let low = max(0, current - before), high = min(titles.count - 1, current + after)
        return (low...high).map { ChapterEntry(index: $0, title: Snippet.cut(titles[$0], limit: titleLimit)) }
    }
}

/// A book the watch can ask the phone to start reading aloud.
public struct RecentBook: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var author: String
    public var progress: Double
    /// A tiny JPEG of the cover, for the row.
    public var cover: Data?
    /// The chapter of the book's place, when it has one.
    public var chapter: Int?
    /// The key colours of this book's own cover, so each row has its own.
    public var keyDark: RGB?
    public var keyLight: RGB?

    public init(id: UUID, title: String, author: String, progress: Double, cover: Data? = nil, chapter: Int? = nil,
                keyDark: RGB? = nil, keyLight: RGB? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.progress = progress
        self.cover = cover
        self.chapter = chapter
        self.keyDark = keyDark
        self.keyLight = keyLight
    }
}

/// Everything the phone tells the watch at once: the open book, if any, and the books read lately.
public struct RemoteState: Codable, Hashable, Sendable {
    public var reading: NowReading?
    public var recent: [RecentBook]
    public var look: WatchLook
    /// When the phone made this state, and its number among the states it made since it started.
    public var sentAt: Date
    public var sequence: Int

    public init(reading: NowReading?, recent: [RecentBook] = [], look: WatchLook = .dark, sentAt: Date = .now, sequence: Int = 0) {
        self.reading = reading
        self.recent = recent
        self.look = look
        self.sentAt = sentAt
        self.sequence = sequence
    }

    /// The same state without the parts that only change now and then: the covers. Live messages carry this.
    public var light: RemoteState {
        var copy = self
        copy.reading?.cover = nil
        copy.recent = recent.map { book in
            var book = book
            book.cover = nil
            return book
        }
        return copy
    }

    /// The same state except for when it was made: two of these differ only if the watch would show something new.
    public func sameContent(as other: RemoteState) -> Bool {
        var a = self, b = other
        a.sentAt = .distantPast
        b.sentAt = .distantPast
        a.sequence = 0
        b.sequence = 0
        return a == b
    }

    /// The same as `other` except for the sentence, small progress and the volume: what changes all the time while
    /// a voice reads, and is not worth the context, the stored copy or the complications at once.
    public func sameExceptLiveDetails(as other: RemoteState) -> Bool {
        var a = self, b = other
        a.reading?.sentence = ""
        b.reading?.sentence = ""
        a.reading?.volume = nil
        b.reading?.volume = nil
        if let pa = a.reading?.progress, let pb = b.reading?.progress, abs(pa - pb) < 0.01 {
            a.reading?.progress = pb
        }
        return a.sameContent(as: b)
    }
}
